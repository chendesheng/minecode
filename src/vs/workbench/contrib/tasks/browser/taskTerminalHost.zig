// Terminal ownership for the local task service. The tasks owner keeps the
// service instance, recent-task persistence, task-to-terminal reuse state and
// all terminal callbacks that were previously fields of TerminalWorkbench.
// The workbench supplies narrow terminal lifecycle callbacks in `Host`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const Window = @import("../../../../base/common/windowDispatch.zig");
const CommandRegistry = @import("../../../browser/commands.zig").CommandRegistry;
const QuickInputService = @import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const files = @import("../../../../platform/files/common/files.zig");
const OutputService = @import("../../output/browser/outputServices.zig").OutputService;
const TextFileService = @import("../../../services/textfile/common/textFileService.zig").TextFileService;
const editor_service_mod = @import("../../../services/editor/browser/editorService.zig");
const editor_group_view = @import("../../../browser/parts/editor/editorGroupView.zig");
const editor_part = @import("../../../browser/parts/editor/editorPart.zig");
const editor_pane = @import("../../../browser/parts/editor/editorPane.zig");
const terminal_service_mod = @import("../../terminal/browser/terminalService.zig");
const TerminalService = terminal_service_mod.TerminalService;
const TerminalInstance = terminal_service_mod.TerminalInstance;
const TerminalTaskSystem = @import("terminalTaskSystem.zig");
const task_types = @import("../common/tasks.zig");
const task_service_mod = @import("abstractTaskService.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybinding_weight = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig").KeybindingWeight;
const configuration_mod = @import("../../../../platform/configuration/common/configuration.zig");
const language_common = @import("../../../services/configuration/common/configuration.zig");
const contracts = @import("../common/taskService.zig");
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");
const descriptors = @import("../../../../platform/instantiation/common/descriptors.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");

const task_recent_storage_key = "workbench.tasks.recent";

const GroupPane = editor_group_view.EditorGroupView(*editor_pane.Tab);

/// Narrow terminal lifecycle surface supplied by the terminal workbench.
pub const Host = struct {
    context: *anyopaque,
    allocator: Allocator,
    io: std.Io,
    window: *Window.Queue,
    commands: *CommandRegistry,
    quick_input: *QuickInputService,
    workspace: *WorkspaceContextService,
    marker_service: ?*MarkerService,
    file_service: files.IFileService,
    output: *OutputService,
    storage: storage_mod.IStorageService,
    configuration: configuration_mod.IConfigurationService,
    text_files: *TextFileService,
    editors: *editor_service_mod.EditorService,
    part: *editor_part.EditorPart(GroupPane),
    user_settings_paths: []const []const u8,
    ensure_terminal_service: *const fn (*anyopaque) anyerror!*TerminalService,
    show_extension_terminal: *const fn (*anyopaque, usize, bool) anyerror!void,
    request_frame: *const fn (*anyopaque) void,
    is_quick_input_visible: *const fn (*anyopaque) bool,
    close_tab: *const fn (*anyopaque, *GroupPane, *editor_pane.Tab) anyerror!void,
    open_path_with_options: *const fn (*anyopaque, []const u8, editor_service_mod.OpenOptions) anyerror!void,
    workspace_folder_path: *const fn (*anyopaque) ?[]const u8,
    open_output_channel: *const fn (*anyopaque, []const u8, bool) anyerror!void,
    on_panel_terminals_removed: *const fn (*anyopaque, *TerminalService) anyerror!void,
};

pub const Controller = struct {
    host: Host,
    instantiation_service: *@import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService,
    service: ?*task_service_mod.AbstractTaskService = null,
    api: contracts.ITaskService = undefined,
    user_tasks_path: ?[]u8 = null,
    task_terminal_ids: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn init(self: *Controller) !void {
        try task_service_mod.AbstractTaskService.registerCommands(self.host.commands, self, getService);
        _ = self.host.commands.bindings.registerKeybindingRule(.{
            .id = "workbench.action.tasks.build",
            .weight = @backingInt(keybinding_weight.WorkbenchContrib),
            .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyB) },
        }) catch {};
    }

    const controller_id = instantiation.ServiceIdentifier(Controller, "taskTerminalHost");

    pub fn register(self: *Controller, services: *@import("../../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection) !void {
        _ = try services.set(controller_id, self);
        _ = try services.setDescriptor(contracts.task_service_id, comptime .{
            .create = create,
            .dispose = release,
            .supports_delayed_instantiation = true,
            .dependencies = &.{ descriptors.dependency(controller_id), descriptors.dependency(contextkey.context_key_service_id) },
        });
    }

    fn create(_: Allocator, accessor: instantiation.ServicesAccessor) !*contracts.ITaskService {
        const self = try accessor.get(controller_id);
        // A failed descriptor publication may retry after construction.
        if (self.service != null) return &self.api;
        const keys = try accessor.get(contextkey.context_key_service_id);
        self.user_tasks_path = userTasksPath(&self.host) catch null;
        errdefer {
            if (self.user_tasks_path) |path| self.host.allocator.free(path);
            self.user_tasks_path = null;
        }
        const service = try self.host.allocator.create(task_service_mod.AbstractTaskService);
        errdefer self.host.allocator.destroy(service);
        try service.initService(self.host.allocator, self.host.commands, self.host.quick_input, &.{}, .{
            .context = self,
            .window = self.host.window,
            .workspace = .{ .context = self.host.workspace, .io = self.host.io },
            .marker_service = self.host.marker_service,
            .file_service = self.host.file_service,
            .user_tasks_path = self.user_tasks_path,
            .output = self.host.output,
            .run_terminal = runTaskInTerminalHost,
            .reuse_terminal = reuseTaskTerminalHost,
            .terminate_terminal = terminateTaskTerminalHost,
            .show_terminal = showTaskTerminalHost,
            .show_output = showTaskOutputHost,
            .open_tasks_config = openTasksConfigHost,
            .resolve_config = resolveTaskConfigVariable,
            .recent_tasks_get = loadRecentTasksHost,
            .recent_tasks_store = storeRecentTasksHost,
            .is_resource_open = isTaskResourceOpen,
            .save_all = saveEditorsBeforeTaskHost,
            .set_configuration = setTaskConfigurationHost,
            .is_quick_input_visible = taskQuickInputVisibleHost,
        });
        errdefer service.deinit();
        try service.bindContextKeys(keys.*);
        service.loadRecentTasks();
        self.service = service;
        self.api = service.interface();
        return &self.api;
    }

    // The window owns the terminal callbacks and must detach them before
    // the terminal and command registries are destroyed.
    fn release(_: Allocator, _: *contracts.ITaskService) void {}

    pub fn getService(self: *Controller) !*task_service_mod.AbstractTaskService {
        const delayed = try self.instantiation_service.getDelayed(contracts.task_service_id);
        _ = try delayed.get();
        return self.service orelse error.ServiceDisposed;
    }

    pub fn deinit(self: *Controller) void {
        task_service_mod.AbstractTaskService.unregisterCommands(self.host.commands, self);
        if (self.service) |service| {
            service.deinit();
            self.host.allocator.destroy(service);
            self.service = null;
        }
        if (self.user_tasks_path) |path| {
            self.host.allocator.free(path);
            self.user_tasks_path = null;
        }
        var terminal_keys = self.task_terminal_ids.keyIterator();
        while (terminal_keys.next()) |key| self.host.allocator.free(key.*);
        self.task_terminal_ids.deinit(self.host.allocator);
    }

    pub fn resolve(context: *anyopaque) !*task_service_mod.AbstractTaskService {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.getService();
    }

    fn rememberTaskTerminal(self: *Controller, task: Value, terminal_id: usize) void {
        const id = task_types.string(task, "_id") orelse return;
        if (self.task_terminal_ids.fetchRemove(id)) |removed| self.host.allocator.free(removed.key);
        const key = self.host.allocator.dupe(u8, id) catch return;
        self.task_terminal_ids.put(self.host.allocator, key, terminal_id) catch self.host.allocator.free(key);
    }

    fn forgetTaskTerminal(self: *Controller, id: []const u8) void {
        if (self.task_terminal_ids.fetchRemove(id)) |removed| self.host.allocator.free(removed.key);
    }

    fn loadRecentTasksHost(context: *anyopaque, a: std.mem.Allocator) anyerror!?[]const Value {
        const self: *Controller = @ptrCast(@alignCast(context));
        const text = self.host.storage.get(task_recent_storage_key, .profile, null) orelse return null;
        const value = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return null;
        return if (value == .array) value.array.items else null;
    }

    fn storeRecentTasksHost(context: *anyopaque, tasks: []const Value) anyerror!void {
        const self: *Controller = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.host.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var array = std.json.Array.init(a);
        try array.appendSlice(tasks);
        const text = try std.json.Stringify.valueAlloc(a, Value{ .array = array }, .{});
        try self.host.storage.store(task_recent_storage_key, .{ .string = text }, .profile, .user);
    }

    fn taskQuickInputVisibleHost(context: *anyopaque) bool {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.host.is_quick_input_visible(self.host.context);
    }

    fn setTaskConfigurationHost(context: *anyopaque, key: []const u8, value: []const u8) anyerror!void {
        const self: *Controller = @ptrCast(@alignCast(context));
        try self.host.configuration.updateValue(key, .{ .string = value }, .USER);
    }

    fn saveEditorsBeforeTaskHost(context: *anyopaque) anyerror!void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (!try self.host.editors.saveAll(self.host.window, false)) return error.SaveFailed;
    }

    fn openOutputPathHost(context: *anyopaque, path: []const u8) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (std.fs.path.isAbsolute(path)) {
            self.host.open_path_with_options(self.host.context, path, .{ .force_text = true }) catch {};
            return;
        }
        const root = self.host.workspace_folder_path(self.host.context) orelse return;
        const full = std.fs.path.join(self.host.allocator, &.{ root, path }) catch return;
        defer self.host.allocator.free(full);
        self.host.open_path_with_options(self.host.context, full, .{ .force_text = true }) catch {};
    }

    fn isTaskResourceOpen(context: ?*anyopaque, path: []const u8) bool {
        const self: *Controller = @ptrCast(@alignCast(context orelse return false));
        return (editor_service_mod.EditorService{ .part = self.host.part }).findOpenFileTab(self.host.io, path) != null;
    }

    fn resolveTaskConfigVariable(context: *anyopaque, a: std.mem.Allocator, key: []const u8) anyerror!?[]const u8 {
        const self: *Controller = @ptrCast(@alignCast(context));
        const value = self.host.configuration.getValue(key) orelse return null;
        return switch (value.*) {
            .string => |text| try a.dupe(u8, text),
            .integer => |number| try std.fmt.allocPrint(a, "{d}", .{number}),
            .float => |number| try std.fmt.allocPrint(a, "{d}", .{number}),
            .bool => |flag| if (flag) "true" else "false",
            else => null,
        };
    }

    fn shouldReuseTaskTerminal(task: Value) bool {
        if (task_types.field(task, "isBackground") == .bool and task_types.field(task, "isBackground").bool) return false;
        const presentation = task_types.field(task, "presentationOptions");
        if (task_types.string(presentation, "panel")) |panel| if (std.mem.eql(u8, panel, "new")) return false;
        if (task_types.field(presentation, "close") == .bool and task_types.field(presentation, "close").bool) return false;
        return true;
    }

    fn displayId(task: Value) []const u8 {
        return task_types.string(task, "_id") orelse "";
    }

    fn allowsSharedTaskTerminal(task: Value) bool {
        const presentation = task_types.field(task, "presentationOptions");
        const panel = task_types.string(presentation, "panel") orelse return true;
        return std.mem.eql(u8, panel, "shared");
    }

    fn reuseTaskTerminalHost(context: *anyopaque, arena: std.mem.Allocator, task: Value) anyerror!?*TerminalInstance {
        const self: *Controller = @ptrCast(@alignCast(context));
        const id = task_types.string(task, "_id") orelse return null;
        const service = try self.host.ensure_terminal_service(self.host.context);
        var terminal_id: ?usize = self.task_terminal_ids.get(id);
        var instance: ?*TerminalInstance = if (terminal_id) |candidate| service.getInstanceFromId(candidate) else null;
        if (instance == null or !instance.?.canReuseProcess()) {
            if (!allowsSharedTaskTerminal(task)) return null;
            const presentation = task_types.field(task, "presentationOptions");
            const desired_group = task_types.string(presentation, "group") orelse displayId(task);
            var candidates = self.task_terminal_ids.valueIterator();
            while (candidates.next()) |candidate_id| {
                const candidate = service.getInstanceFromId(candidate_id.*) orelse continue;
                if (!candidate.canReuseProcess()) continue;
                if (candidate.task_group) |group| if (!std.mem.eql(u8, group, desired_group)) continue;
                terminal_id = candidate.id;
                instance = candidate;
                break;
            }
        }
        const reusable = instance orelse return null;
        if (!reusable.canReuseProcess()) return null;
        const terminal_id_value = terminal_id orelse return null;
        const shell = if (service.profiles.defaultProfile()) |profile| profile.path else if (@import("builtin").os.tag == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh";
        const launch = try TerminalTaskSystem.launchConfig(arena, task, shell);
        const reused = try service.reuseTaskTerminal(terminal_id_value, launch) orelse {
            self.forgetTaskTerminal(id);
            return null;
        };
        self.rememberTaskTerminal(task, reused.id);
        const presentation_options = task_types.field(task, "presentationOptions");
        if (task_types.field(presentation_options, "clear") == .bool and task_types.field(presentation_options, "clear").bool) {
            reused.emulator.feed("\x1b[2J\x1b[3J\x1b[H");
        }
        const show_reuse = task_types.field(presentation_options, "showReuseMessage");
        reused.show_reuse_message = show_reuse != .bool or show_reuse.bool;
        reused.setTaskGroup(task_types.string(presentation_options, "group") orelse displayId(task));
        if (task_types.field(presentation_options, "echo") != .bool or task_types.field(presentation_options, "echo").bool) {
            if (try TerminalTaskSystem.commandDisplay(arena, task)) |command_line| {
                reused.emulator.feed(try std.fmt.allocPrint(arena, "\r\n> {s}\r\n", .{command_line}));
            }
        }
        const presentation = task_types.field(task, "presentationOptions");
        const reveal = task_types.field(presentation, "reveal");
        const focus = task_types.field(presentation, "focus");
        if (reveal != .integer or reveal.integer == 1) try self.host.show_extension_terminal(self.host.context, reused.id, !(focus == .bool and focus.bool));
        self.host.request_frame(self.host.context);
        return reused;
    }

    fn runTaskInTerminalHost(context: *anyopaque, arena: std.mem.Allocator, task: Value) anyerror!?*TerminalInstance {
        const self: *Controller = @ptrCast(@alignCast(context));
        const service = try self.host.ensure_terminal_service(self.host.context);
        const shell = if (service.profiles.defaultProfile()) |profile| profile.path else if (@import("builtin").os.tag == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh";
        const launch = try TerminalTaskSystem.launchConfig(arena, task, shell);
        const instance = try service.createExtensionTerminal(launch);
        instance.reuse_on_exit = shouldReuseTaskTerminal(task);
        const presentation = task_types.field(task, "presentationOptions");
        const show_reuse = task_types.field(presentation, "showReuseMessage");
        instance.show_reuse_message = show_reuse != .bool or show_reuse.bool;
        instance.setTaskGroup(task_types.string(presentation, "group") orelse displayId(task));
        if (task_types.field(presentation, "echo") != .bool or task_types.field(presentation, "echo").bool) {
            if (try TerminalTaskSystem.commandDisplay(arena, task)) |command_line| {
                instance.emulator.feed(try std.fmt.allocPrint(arena, "\r\n> {s}\r\n", .{command_line}));
            }
        }
        self.rememberTaskTerminal(task, instance.id);
        const reveal = task_types.field(presentation, "reveal");
        const focus = task_types.field(presentation, "focus");
        const show = reveal != .integer or reveal.integer == 1;
        if (show) try self.host.show_extension_terminal(self.host.context, instance.id, !(focus == .bool and focus.bool));
        self.host.request_frame(self.host.context);
        return instance;
    }

    fn terminateTaskTerminalHost(context: *anyopaque, id: usize) anyerror!void {
        const self: *Controller = @ptrCast(@alignCast(context));
        const service = try self.host.ensure_terminal_service(self.host.context);
        if (service.disposePanelInstance(id, .user)) {
            _ = try self.host.on_panel_terminals_removed(self.host.context, service);
            return;
        }
        for (self.host.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = @import("../../terminal/browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                instance.exit_reason = .user;
                try self.host.close_tab(self.host.context, pane, tab);
                return;
            }
        }
    }

    fn showTaskTerminalHost(context: *anyopaque, id: usize, focus: bool) anyerror!void {
        const self: *Controller = @ptrCast(@alignCast(context));
        try self.host.show_extension_terminal(self.host.context, id, !focus);
    }

    fn showTaskOutputHost(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.host.open_output_channel(self.host.context, @import("../../../services/output/common/output.zig").TASKS_OUTPUT_CHANNEL_ID, true) catch {};
        self.host.request_frame(self.host.context);
    }

    fn tasksConfigPath(self: *Controller, file: task_service_mod.TaskConfigFile) !?[]u8 {
        switch (file) {
            .workspace => {
                const folder = self.host.workspace_folder_path(self.host.context) orelse return null;
                return try language_common.folderConfigPath(self.host.allocator, folder, "tasks.json");
            },
            .user => {
                if (self.host.user_settings_paths.len == 0) return null;
                for (self.host.user_settings_paths) |path| {
                    if (!std.mem.endsWith(u8, path, "settings.json")) continue;
                    return try std.fs.path.join(self.host.allocator, &.{ std.fs.path.dirname(path) orelse path, "tasks.json" });
                }
                return null;
            },
        }
    }

    fn openTasksConfigHost(context: *anyopaque, file: task_service_mod.TaskConfigFile) anyerror!void {
        const self: *Controller = @ptrCast(@alignCast(context));
        const path = (try self.tasksConfigPath(file)) orelse return error.TaskConfigUnavailable;
        defer self.host.allocator.free(path);
        if (!self.host.text_files.exists(path)) {
            self.host.text_files.write(path, "{\n\t\"version\": \"2.0.0\",\n\t\"tasks\": []\n}\n") catch {};
        }
        try self.host.open_path_with_options(self.host.context, path, .{});
    }

    fn userTasksPath(host: *const Host) !?[]u8 {
        for (host.user_settings_paths) |path| {
            if (!std.mem.endsWith(u8, path, "settings.json")) continue;
            return try std.fs.path.join(host.allocator, &.{ std.fs.path.dirname(path) orelse path, "tasks.json" });
        }
        return null;
    }
};
