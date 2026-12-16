// Port of `src/vs/workbench/contrib/tasks/browser/runAutomaticTasks.ts`.
// Native workspace tasks have synchronous task-system information and no
// reconnectable terminal sessions. The dialog service hosts the permission
// choices. The workspace trust service currently trusts selected roots.
const std = @import("std");
const contracts = @import("../common/taskService.zig");
const Task = @import("../common/tasks.zig").Task;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const storage = @import("../../../../platform/storage/common/storage.zig");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const trust = @import("../../../../platform/workspace/common/workspaceTrust.zig");
const event = @import("../../../../base/common/event.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const allow_setting = "task.allowAutomaticTasks";
const prompted_key = "task.hasPromptedForAutomaticTasks.v2";

pub const RunAutomaticTasks = struct {
    // The terminal supplies its deadline queue, workspace task file command
    // and Tasks output channel at the contribution boundary.
    pub const Dependencies = struct {
        allocator: std.mem.Allocator,
        window: ?*dispatch.Queue = null,
        commands: *@import("../../../browser/commands.zig").CommandRegistry,
        output: ?*@import("../../output/browser/outputServices.zig").OutputService = null,
    };

    dependencies: Dependencies,
    service: contracts.ITaskService,
    workspace_trust: trust.IWorkspaceTrustManagementService,
    trust_listener: ?event.SignalSubscription = null,
    config: configuration.IConfigurationService,
    store: ?storage.IStorageService = null,
    dialogs_service: ?dialogs.IDialogService = null,
    has_run_tasks: bool = false,
    config_listener: ?event.SignalSubscription = null,
    timeout: dispatch.Task = .{},
    prompt: ?dialogs.IDialogHandle = null,
    arena: std.heap.ArenaAllocator,
    tasks: std.ArrayList(std.json.Value) = .empty,

    pub fn createContribution(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, args: *Dependencies) !Disposable {
        const service = try accessor.get(contracts.task_service_id);
        const management = try accessor.get(trust.workspace_trust_management_service_id);
        const config = try accessor.get(configuration.configuration_service_id);
        const self = try init(args.*, service.*, management.*, config.*);
        errdefer self.deinit();
        self.store = (try accessor.get(storage.storage_service_id)).*;
        self.dialogs_service = (try accessor.get(dialogs.dialog_service_id)).*;
        try self.tryRunTasks();
        return .from(RunAutomaticTasks, self, deinit);
    }
    pub fn init(dependencies: Dependencies, service: contracts.ITaskService, workspace_trust: trust.IWorkspaceTrustManagementService, config: configuration.IConfigurationService) !*RunAutomaticTasks {
        const self = try dependencies.allocator.create(RunAutomaticTasks);
        errdefer dependencies.allocator.destroy(self);
        self.* = .{
            .dependencies = dependencies,
            .workspace_trust = workspace_trust,
            .service = service,
            .config = config,
            .arena = .init(dependencies.allocator),
            .timeout = .{ .queue = dependencies.window, .context = self, .run = timedOut },
        };
        self.config_listener = try service.on_did_change_task_config.listenDisposable(self, configurationChanged);
        errdefer self.stopWaiting();
        if (workspace_trust.on_did_change_trust) |changes| self.trust_listener = try changes.listenDisposable(self, trustChanged);
        return self;
    }
    pub fn deinit(self: *RunAutomaticTasks) void {
        if (self.trust_listener) |listener| listener.dispose();
        if (self.prompt) |prompt| prompt.cancel();
        self.stopWaiting();
        self.arena.deinit();
        self.dependencies.allocator.destroy(self);
    }
    fn stopWaiting(self: *RunAutomaticTasks) void {
        self.timeout.cancel();
        if (self.config_listener) |listener| listener.dispose();
        self.config_listener = null;
    }
    fn timedOut(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *RunAutomaticTasks = @ptrCast(@alignCast(ctx));
        self.stopWaiting();
        return false;
    }
    fn trustChanged(_: bool, self: *RunAutomaticTasks) !void {
        try self.tryRunTasks();
    }
    fn configurationChanged(_: void, self: *RunAutomaticTasks) !void {
        if (!self.has_run_tasks) return self.tryRunTasks();
        if (self.timeout.at != null) try self.findAutoTasks(false);
    }
    fn enabled(self: *RunAutomaticTasks) bool {
        const value = self.config.getValue(allow_setting) orelse return false;
        return value.* == .string and std.mem.eql(u8, value.string, "on");
    }
    pub fn tryRunTasks(self: *RunAutomaticTasks) !void {
        if (self.has_run_tasks or !self.workspace_trust.isWorkspaceTrusted()) return;
        const inspected = self.config.inspect(allow_setting, .{});
        if (inspected.user != null) if (inspected.value) |value| {
            if (value.* == .string and std.mem.eql(u8, value.string, "off")) return;
        };
        self.has_run_tasks = true;
        try self.findAutoTasks(true);
    }
    fn findAutoTasks(self: *RunAutomaticTasks, wait: bool) !void {
        const a = self.arena.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        for (try self.service.getWorkspaceTasks(a)) |value| {
            const task = Task.fromJson(a, value) catch continue;
            if (task.run_options.run_on != .folder_open) continue;
            try self.tasks.append(a, value);
            try names.append(a, task.name);
        }
        if (names.items.len == 0 and wait) {
            if (self.timeout.queue) |queue| {
                self.timeout.schedule(@import("../../../../base/common/timeCompat.zig").milliTimestamp(queue.io) + 10000);
                return;
            }
        }
        self.stopWaiting();
        if (names.items.len == 0) return;
        if (self.enabled()) return self.runTasks();
        const store = self.store orelse return;
        if (std.mem.eql(u8, store.get(prompted_key, .workspace, null) orelse "", "true")) return;
        const dialog = self.dialogs_service orelse return;
        self.prompt = try dialog.prompt(.{
            .message = "Do you want to allow automatic tasks to run in all trusted workspaces?",
            .detail = try std.fmt.allocPrint(a, "This workspace has tasks ({s}) that can launch processes automatically when you open this workspace.", .{try std.mem.join(a, ", ", names.items)}),
            .buttons = &.{ "Allow", "Disallow", "Open File" },
            .severity = .Info,
        }, .{ .context = self, .complete = onPrompt });
        try store.store(prompted_key, .{ .boolean = true }, .workspace, .machine);
    }
    fn onPrompt(ctx: *anyopaque, selected: ?usize) void {
        const self: *RunAutomaticTasks = @ptrCast(@alignCast(ctx));
        self.prompt = null;
        const choice = selected orelse return;
        if (choice == 2) {
            self.dependencies.commands.execute("workbench.action.tasks.openWorkspaceFileTasks") catch {};
            return;
        }
        self.config.updateValue(allow_setting, .{ .string = if (choice == 0) "on" else "off" }, .USER) catch |err| {
            std.log.warn("Updating automatic task setting: {s}", .{@errorName(err)});
            return;
        };
        if (choice == 0) self.runTasks();
    }
    fn runTasks(self: *RunAutomaticTasks) void {
        for (self.tasks.items) |task| self.service.runTask(task) catch {
            if (self.dependencies.output) |output| output.append("tasks", "Task system: automatic task could not be started\n") catch {};
        };
        self.tasks = .empty;
        _ = self.arena.reset(.free_all);
    }
};
