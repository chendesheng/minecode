// Port of `src/vs/workbench/contrib/tasks/browser/runAutomaticTasks.ts`.
// Native workspace tasks have synchronous task-system information and no
// reconnectable terminal sessions. The dialog service hosts the permission
// choices. The workspace trust service currently trusts selected roots.
const std = @import("std");
const TaskService = @import("abstractTaskService.zig").AbstractTaskService;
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
    service: *TaskService,
    workspace_trust: trust.IWorkspaceTrustManagementService,
    trust_listener: ?event.SignalSubscription = null,
    config: ?configuration.IConfigurationService = null,
    store: ?storage.IStorageService = null,
    dialogs_service: ?dialogs.IDialogService = null,
    has_run_tasks: bool = false,
    config_listener: ?event.SignalSubscription = null,
    timeout: dispatch.Task = .{},
    prompt: ?dialogs.IDialogHandle = null,
    arena: std.heap.ArenaAllocator,
    tasks: std.ArrayList(std.json.Value) = .empty,

    pub fn createContribution(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, service: **TaskService) !Disposable {
        const management = try accessor.get(trust.workspace_trust_management_service_id);
        const self = try init(service.*, management.*);
        errdefer self.deinit();
        self.config = (try accessor.get(configuration.configuration_service_id)).*;
        self.store = (try accessor.get(storage.storage_service_id)).*;
        self.dialogs_service = (try accessor.get(dialogs.dialog_service_id)).*;
        try self.tryRunTasks();
        return .from(RunAutomaticTasks, self, deinit);
    }
    pub fn init(service: *TaskService, workspace_trust: trust.IWorkspaceTrustManagementService) !*RunAutomaticTasks {
        const self = try service.allocator.create(RunAutomaticTasks);
        errdefer service.allocator.destroy(self);
        self.* = .{ .workspace_trust = workspace_trust, .service = service, .arena = .init(service.allocator), .timeout = .{ .queue = service.host.window, .context = self, .run = timedOut } };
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
        self.service.allocator.destroy(self);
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
    fn enabled(self: *RunAutomaticTasks) !bool {
        if (self.config) |config| {
            const value = config.getValue(allow_setting) orelse return false;
            return value.* == .string and std.mem.eql(u8, value.string, "on");
        }
        const resolve = self.service.host.resolve_config orelse return false;
        const a = self.arena.allocator();
        const value = try resolve(self.service.host.context, a, allow_setting) orelse return false;
        return std.mem.eql(u8, value, "on");
    }
    pub fn tryRunTasks(self: *RunAutomaticTasks) !void {
        if (self.has_run_tasks) return;
        if (!self.workspace_trust.isWorkspaceTrusted()) return;
        if (self.config) |config| {
            const inspected = config.inspect(allow_setting, .{});
            if (inspected.user != null) if (inspected.value) |value| {
                if (value.* == .string and std.mem.eql(u8, value.string, "off")) return;
            };
        } else if (!try self.enabled()) return;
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
        if (try self.enabled()) return self.runTasks();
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
            if (self.service.host.open_tasks_config) |open| open(self.service.host.context, .workspace) catch {};
            return;
        }
        self.config.?.updateValue(allow_setting, .{ .string = if (choice == 0) "on" else "off" }, .USER) catch |err| {
            std.log.warn("Updating automatic task setting: {s}", .{@errorName(err)});
            return;
        };
        if (choice == 0) self.runTasks();
    }
    fn runTasks(self: *RunAutomaticTasks) void {
        for (self.tasks.items) |task| self.service.interface().runTask(task) catch self.service.logOutput("Task system: automatic task could not be started\n");
        self.tasks = .empty;
        _ = self.arena.reset(.free_all);
    }
};
