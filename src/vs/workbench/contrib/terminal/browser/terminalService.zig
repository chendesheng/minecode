// Port of the panel-location subset of
// `src/vs/workbench/contrib/terminal/browser/terminalService.ts` and
// `terminalGroupService.ts`.
//
// The service resolves profiles and owns the panel and editor instance hosts.
// Like TerminalProcessManager.relaunch -> createProcess, fresh and reused
// terminals resolve the same launch options. At the local PTY boundary,
// resolveExecutable performs TerminalProcess._validateExecutable's PATH
// lookup before execve. Remote terminals are outside the local PTY host.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const terminal = @import("../../../../platform/terminal/common/terminal.zig");
const profiles_mod = @import("../../../../platform/terminal/node/terminalProfiles.zig");
const profiles_common = @import("../../../../platform/terminal/common/terminalProfiles.zig");
const pty = @import("../../../../platform/terminal/node/pty.zig");
const emulator = @import("./terminalEmulator.zig");
const instance_mod = @import("./terminalInstance.zig");
const group_mod = @import("./terminalGroup.zig");
const TerminalEditorService = @import("./terminalEditorService.zig").TerminalEditorService;
const ui = @import("ui");
const configuration_mod = @import("../common/terminalConfiguration.zig");
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;

const Tab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
const GroupView = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(GroupView);
const GroupDirection = @import("../../../services/editor/common/editorGroupsService.zig").GroupDirection;

pub const TerminalInstance = instance_mod.TerminalInstance;
pub const TerminalGroup = group_mod.TerminalGroup;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const EnvironmentVariableService = @import("../common/environmentVariableService.zig").EnvironmentVariableService;

pub const Options = struct {
    keyboard: ?TerminalInstance.Keyboard = null,
    workspace_root: ?[]const u8 = null,
    window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
    exit_handler: ?instance_mod.ExitHandler = null,
    configuration: ?*ConfigurationService = null,
    configuration_api: ?@import("../../../../platform/configuration/common/configuration.zig").IConfigurationService = null,
    colors: emulator.Colors = .{},
    multi_root: bool = false,
    /// Test seam: replaces the process/env/cwd resolution.
    launch: ?*const fn (*TerminalService, Allocator) anyerror!*TerminalInstance = null,
    /// Out-of-process native pty host. Null keeps the in-process test seam.
    pty_host: ?*@import("../../../../platform/terminal/node/ptyHostService.zig").PtyHostService = null,
};

/// Extension-owned shell launch config. Process/environment resolution stays
/// with TerminalService, rather than launching a separate process from RPC.
pub const LaunchConfig = struct {
    ext_host_id: ?[]const u8 = null,
    extension_pty: ?@import("terminalProcessExtHostProxy.zig").Host = null,
    name: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    raw_args: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    env: []const pty.EnvVar = &.{},
    strict_env: bool = false,
    hidden_from_user: bool = false,
    initial_text: ?[]const u8 = null,
    split_parent: ?usize = null,
};

const ReadinessKind = enum { output, exit };

const ReadinessSource = struct {
    service: *TerminalService,
    instance: *TerminalInstance,
    kind: ReadinessKind,
    registration: ui.host_loop.FdRegistration,
    input_subscription: ?SignalSubscription = null,
};

pub const TerminalService = struct {
    allocator: Allocator,
    io: Io,
    options: Options,
    config: configuration_mod.Config,
    config_arena: std.heap.ArenaAllocator,
    profiles: profiles_mod.Profiles,
    group: TerminalGroup,
    editor: TerminalEditorService,
    background: std.ArrayList(*TerminalInstance),
    environment_collections: EnvironmentVariableService,
    profile_service: @import("terminalProfileService.zig").TerminalProfileService,
    on_did_create_instance: Emitter(*TerminalInstance),
    contributions: @import("terminalExtensions.zig").TerminalContributionRegistry = .{},
    next_id: usize = 1,
    on_did_change_output: Emitter(void),
    failure: ?anyerror = null,
    readiness_loop: ?*ui.HostLoop = null,
    readiness_sources: std.ArrayList(*ReadinessSource) = .empty,
    readiness_group_subscription: ?SignalSubscription = null,
    readiness_editor_subscription: ?SignalSubscription = null,
    readiness_pty_host_registration: ?ui.host_loop.FdRegistration = null,
    readiness_pty_host_fd: ?i32 = null,

    pub fn init(allocator: Allocator, io: Io, options: Options) !*TerminalService {
        const self = try allocator.create(TerminalService);
        errdefer allocator.destroy(self);
        const shell_env = shellFromEnvironment();
        var config_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer config_arena.deinit();
        const config = try cloneConfig(config_arena.allocator(), configuration_mod.Config.load(options.configuration));
        var profiles = try profiles_mod.detectProfiles(allocator, io, .{
            .default_profile_name = config.default_profile_name,
            .shell_env = shell_env,
        });
        errdefer profiles.deinit();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .config = config,
            .config_arena = config_arena,
            .profiles = profiles,
            .group = TerminalGroup.init(allocator),
            .editor = TerminalEditorService.init(allocator),
            .background = .empty,
            .environment_collections = .init(allocator),
            .profile_service = .init(allocator, options.window),
            .on_did_create_instance = .init(allocator),
            .on_did_change_output = .init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *TerminalService) void {
        self.detachReadiness();
        for (0..self.instanceCount()) |index| {
            const instance = self.instanceAt(index).?;
            if (instance.exit_reason == .unknown) instance.exit_reason = .shutdown;
        }
        for (self.background.items) |instance| instance.deinit();
        self.background.deinit(self.allocator);
        self.profile_service.deinit();
        self.environment_collections.deinit();
        self.on_did_create_instance.deinit();
        self.group.deinit();
        self.editor.deinit();
        self.contributions.deinit(self.allocator);
        self.on_did_change_output.deinit();
        self.readiness_sources.deinit(self.allocator);
        self.profiles.deinit();
        self.config_arena.deinit();
        self.allocator.destroy(self);
    }

    pub fn count(self: *const TerminalService) usize {
        return self.group.count();
    }

    pub fn active(self: *const TerminalService) ?*TerminalInstance {
        return self.group.activeInstance();
    }

    pub fn at(self: *const TerminalService, index: usize) ?*TerminalInstance {
        return self.group.at(index);
    }

    pub fn create(self: *TerminalService) !*TerminalInstance {
        const instance = try self.createInstance(null);
        errdefer instance.deinit();
        try self.group.add(instance);
        return instance;
    }

    pub fn split(self: *TerminalService, index: usize) !void {
        const parent = self.at(index) orelse return;
        const instance = try self.createInstance(parent);
        errdefer instance.deinit();
        try self.group.split(index, instance);
    }

    pub fn createWithProfile(self: *TerminalService, profile: terminal.ITerminalProfile) !*TerminalInstance {
        const instance = try self.createInstanceWithProfile(profile);
        errdefer instance.deinit();
        try self.group.add(instance);
        return instance;
    }

    pub fn createInstanceWithProfile(self: *TerminalService, profile: terminal.ITerminalProfile) !*TerminalInstance {
        return self.launchInstance(null, &profile, null, null);
    }

    /// The current default profile is resolved at launch, so a settings
    /// update takes effect for the next terminal without restarting the PTY host.
    pub fn defaultProfile(self: *const TerminalService) ?*const terminal.ITerminalProfile {
        if (self.options.configuration_api) |configuration| {
            const key = terminal.defaultProfileSettingId(terminal.currentOperatingSystem());
            if (configuration.getValue(key)) |value| {
                if (value.* == .string) if (self.profiles.find(value.string)) |profile| return profile;
            }
        }
        return self.profiles.defaultProfile();
    }

    pub fn createInstance(self: *TerminalService, parent: ?*TerminalInstance) !*TerminalInstance {
        return self.launchInstance(parent, self.defaultProfile(), null, null);
    }

    pub fn createEditor(self: *TerminalService, pane: *GroupView, parent: ?*TerminalInstance) !*Tab {
        const instance = try self.createInstance(parent);
        errdefer instance.deinit();
        return self.editor.openEditor(self.allocator, pane, instance);
    }

    pub fn createEditorWithProfile(self: *TerminalService, pane: *GroupView, profile: terminal.ITerminalProfile, rename: bool) !*Tab {
        const instance = try self.createInstanceWithProfile(profile);
        errdefer instance.deinit();
        if (rename) try instance.rename(profile.profile_name);
        return self.editor.openEditor(self.allocator, pane, instance);
    }

    pub fn createEditorToSide(self: *TerminalService, part: *EditorPart, direction: GroupDirection, parent: ?*TerminalInstance) !*Tab {
        const source = part.activeView() orelse return error.GroupPaneMissing;
        if (try part.findGroup(.{ .direction = direction }, source, false)) |target| {
            return self.createEditor(target, parent);
        }
        const pane = try part.splitGroup(source, if (direction == .DOWN) .vertical else .horizontal, false);
        errdefer _ = part.removeView(pane);
        return self.createEditor(pane, parent);
    }

    /// Transfer the resource without disposing its PTY. Open before detach
    /// so allocation failure cannot orphan the panel instance.
    pub fn moveToEditor(self: *TerminalService, pane: *GroupView, index: usize) !void {
        const instance = self.at(index) orelse return;
        _ = try self.editor.openEditor(self.allocator, pane, instance);
        _ = self.group.detach(index);
    }

    pub fn moveToTerminalView(self: *TerminalService, pane: *GroupView, tab: *Tab, host: GroupView.CloseHost) !void {
        const input = @import("terminalEditorInput.zig").TerminalEditorInput.get(tab.input) orelse return;
        try self.group.instances.ensureUnusedCapacity(self.group.allocator, 1);
        try self.editor.instances.ensureUnusedCapacity(self.editor.allocator, 1);
        const instance = input.detachInstance();
        host.close_tab(host.context, pane, tab) catch |err| {
            // A close can report an allocation failure after removing the tab.
            if (host.is_alive(host.context, pane, tab)) {
                input.registerInstance(&self.editor);
                return err;
            }
            try self.group.add(instance);
            return err;
        };
        try self.group.add(instance);
    }

    pub fn splitSelectedTabs(self: *TerminalService, index: usize) !void {
        if (!(self.at(index) orelse return).tab_selected) return self.split(index);
        var source = self.count();
        while (source > 0) {
            source -= 1;
            if (self.at(source).?.tab_selected) try self.split(source);
        }
        self.group.clearTabSelection();
    }

    pub fn killSelectedTabs(self: *TerminalService, index: usize) void {
        if (!(self.at(index) orelse return).tab_selected) return self.kill(index);
        var source = self.count();
        while (source > 0) {
            source -= 1;
            if (self.at(source).?.tab_selected) self.kill(source);
        }
    }

    pub fn joinSelectedTabs(self: *TerminalService) !void {
        var selected: std.ArrayList(*TerminalInstance) = .empty;
        defer selected.deinit(self.allocator);
        for (self.group.instances.items) |instance| {
            if (instance.tab_selected) try selected.append(self.allocator, instance);
        }
        try self.group.joinInstances(selected.items);
    }

    pub fn createForTask(self: *TerminalService, profile: terminal.ITerminalProfile, cwd: ?[]const u8) !*TerminalInstance {
        const instance = try self.launchInstance(null, &profile, cwd, null);
        errdefer instance.deinit();
        try instance.rename(profile.profile_name);
        try self.group.add(instance);
        return instance;
    }

    pub fn createExtensionTerminal(self: *TerminalService, config: LaunchConfig) !*TerminalInstance {
        const parent = if (config.split_parent) |id| self.getInstanceFromId(id) else null;
        const instance = try self.launchInstance(parent, self.defaultProfile(), config.cwd, config);
        errdefer instance.deinit();
        if (config.hidden_from_user) {
            try self.background.append(self.allocator, instance);
        } else if (parent) |value| {
            for (self.group.instances.items, 0..) |candidate, index| {
                if (candidate == value) {
                    try self.group.split(index, instance);
                    return instance;
                }
            }
            try self.group.add(instance);
        } else try self.group.add(instance);
        return instance;
    }

    /// Relaunches an exited native terminal for task reuse. Returns null when
    /// the instance is gone, still running, or extension-owned.
    pub fn reuseTaskTerminal(self: *TerminalService, id: usize, config: LaunchConfig) !?*TerminalInstance {
        const instance = self.getInstanceFromId(id) orelse return null;
        if (config.extension_pty != null or !instance.canReuseProcess()) return null;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const options = try self.resolveLaunchOptions(arena.allocator(), null, self.defaultProfile(), config.cwd, config);
        try instance.reuseProcess(options);
        return instance;
    }

    pub fn showInstance(self: *TerminalService, id: usize) !bool {
        for (self.group.instances.items, 0..) |instance, index| {
            if (instance.id == id) {
                _ = self.group.setActive(index);
                return true;
            }
        }
        for (self.background.items, 0..) |instance, index| {
            if (instance.id != id) continue;
            try self.group.instances.ensureUnusedCapacity(self.group.allocator, 1);
            _ = self.background.orderedRemove(index);
            try self.group.add(instance);
            return true;
        }
        return false;
    }

    pub fn disposePanelInstance(self: *TerminalService, id: usize, reason: terminal.TerminalExitReason) bool {
        for (self.group.instances.items, 0..) |instance, index| {
            if (instance.id != id) continue;
            instance.exit_reason = reason;
            self.group.remove(index);
            return true;
        }
        return self.disposeBackgroundInstance(id, reason);
    }

    pub fn disposeBackgroundInstance(self: *TerminalService, id: usize, reason: terminal.TerminalExitReason) bool {
        for (self.background.items, 0..) |instance, index| {
            if (instance.id != id) continue;
            _ = self.background.orderedRemove(index);
            instance.exit_reason = reason;
            instance.deinit();
            return true;
        }
        return false;
    }

    fn launchInstance(self: *TerminalService, parent: ?*TerminalInstance, profile: ?*const terminal.ITerminalProfile, requested_cwd: ?[]const u8, extension: ?LaunchConfig) !*TerminalInstance {
        if (self.options.launch) |launch| {
            const instance = try launch(self, self.allocator);
            instance.keyboard = self.options.keyboard;
            self.on_did_create_instance.fire(instance) catch {};
            return instance;
        }

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const options = try self.resolveLaunchOptions(arena.allocator(), parent, profile, requested_cwd, extension);
        const instance = try TerminalInstance.create(self.allocator, self.io, self.next_id, options);
        self.next_id += 1;
        instance.keyboard = self.options.keyboard;
        self.on_did_create_instance.fire(instance) catch {};
        return instance;
    }

    fn resolveLaunchOptions(self: *TerminalService, scratch: Allocator, parent: ?*TerminalInstance, profile: ?*const terminal.ITerminalProfile, requested_cwd: ?[]const u8, extension: ?LaunchConfig) !instance_mod.Options {
        const custom_shell = if (extension) |config| config.shell else null;
        const custom_pty = if (extension) |config| config.extension_pty else null;
        const shell = if (custom_pty != null) "" else if (custom_shell) |value| try resolveExecutable(scratch, self.io, value) else if (profile) |value| value.path else shellFromEnvironment() orelse (if (terminal.is_windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh");
        const default_args = if (custom_pty != null) &.{} else if (custom_shell != null) profiles_mod.defaultArgs(shell) else if (profile) |value| value.args else &.{};
        const args = if (extension) |config| config.args orelse default_args else default_args;
        const process_name = profiles_common.shellName(shell);
        const profile_name = if (custom_pty != null) (if (extension) |config| config.name orelse "Extension terminal" else "Extension terminal") else if (profile) |value| value.profile_name else process_name;
        const split_cwd = if (parent) |instance| switch (configuration_mod.Config.load(self.options.configuration).split_cwd) {
            .workspaceRoot => self.options.workspace_root,
            .initial => instance.initial_cwd,
            .inherited => instance.cwd orelse instance.initial_cwd,
        } else null;
        const cwd = if (requested_cwd) |path| (try resolveCwd(scratch, self.options.workspace_root, path)) orelse path else split_cwd orelse try resolveCwd(scratch, self.options.workspace_root, if (extension != null) null else self.config.cwd);
        const strict_env = if (extension) |config| config.strict_env else false;
        var env: std.ArrayList(pty.EnvVar) = .empty;
        if (!strict_env) try env.appendSlice(scratch, try self.buildEnvironment(scratch));
        if (extension) |config| try env.appendSlice(scratch, config.env);
        if (!strict_env) try self.environment_collections.apply(scratch, &env, if (self.config.inherit_env) lookupEnvironment else null, if (self.options.workspace_root != null) 0 else null);

        return .{
            .contributions = &self.contributions,
            .shell = shell,
            .args = args,
            .raw_args = if (extension) |config| config.raw_args else null,
            .window = self.options.window,
            .extension_pty = custom_pty,
            .pty_host = self.options.pty_host,
            .exit_handler = self.options.exit_handler,
            .cwd = cwd,
            .env = env.items,
            .creation_env = if (extension) |config| config.env else &.{},
            .ext_host_id = if (extension) |config| config.ext_host_id else null,
            .name = if (extension) |config| config.name else null,
            .hidden_from_user = if (extension) |config| config.hidden_from_user else false,
            .initial_text = if (extension) |config| config.initial_text else null,
            .inherit_env = !strict_env and self.config.inherit_env,
            .scrollback_lines = self.config.scrollback,
            .colors = self.options.colors,
            .profile_name = profile_name,
            .workspace_folder = self.options.workspace_root,
            .title_template = self.config.title,
            .description_template = self.config.description,
            .separator = self.config.separator,
            .multi_root = self.options.multi_root,
        };
    }

    pub fn killActive(self: *TerminalService) void {
        if (self.group.count() == 0) return;
        self.kill(self.group.active);
    }

    pub fn kill(self: *TerminalService, index: usize) void {
        const instance = self.at(index) orelse return;
        if (instance.exit_reason == .unknown) instance.exit_reason = .user;
        self.group.remove(index);
    }

    pub fn next(self: *TerminalService) void {
        self.group.next();
    }

    pub fn previous(self: *TerminalService) void {
        self.group.previous();
    }

    pub fn setActive(self: *TerminalService, index: usize) bool {
        return self.group.setActive(index);
    }

    pub fn layout(self: *TerminalService, content: ui.Rect) void {
        for (self.group.instances.items, 0..) |instance, index| {
            const rect = self.group.paneRect(content, index);
            const cols: u16 = @intCast(@min(rect.w.snap(), std.math.maxInt(u16)));
            const rows: u16 = @intCast(@min(rect.h.snap(), std.math.maxInt(u16)));
            if (cols > 0 and rows > 0) instance.layout(cols, rows);
        }
    }

    /// Focus comes from the host's active-part and group events, not from a
    /// terminal paint pass. Returns whether mouse capture must be cleared.
    pub fn setFocusedInstance(self: *TerminalService, focused_instance: ?*TerminalInstance) bool {
        var changed = false;
        for (0..self.instanceCount()) |index| {
            const instance = self.instanceAt(index).?;
            changed = instance.setFocused(instance == focused_instance) or changed;
        }
        return changed;
    }

    pub fn getInstanceFromId(self: *const TerminalService, id: usize) ?*TerminalInstance {
        for (0..self.instanceCount()) |index| {
            const instance = self.instanceAt(index).?;
            if (instance.id == id) return instance;
        }
        return null;
    }

    pub fn instanceCount(self: *const TerminalService) usize {
        return self.count() + self.editor.instances.items.len + self.background.items.len;
    }

    pub fn instanceAt(self: *const TerminalService, index: usize) ?*TerminalInstance {
        if (index < self.count()) return self.at(index);
        const editor_index = index - self.count();
        if (editor_index < self.editor.instances.items.len) return self.editor.instances.items[editor_index];
        const background_index = editor_index - self.editor.instances.items.len;
        if (background_index >= self.background.items.len) return null;
        return self.background.items[background_index];
    }

    /// Registers the terminal transport's readiness with the owning host loop.
    /// Only POSIX processes use descriptor readiness; Windows instances drive
    /// their existing window-queue native-ready task instead.
    pub fn attachReadiness(self: *TerminalService, loop: *ui.HostLoop) !void {
        if (comptime builtin.os.tag == .windows) return;
        if (self.readiness_loop == loop) return;
        self.detachReadiness();
        self.readiness_loop = loop;
        self.readiness_group_subscription = try self.group.on_did_change_instances.listenSignal(self, readinessInstancesChanged);
        errdefer if (self.readiness_group_subscription) |subscription| subscription.dispose();
        self.readiness_editor_subscription = try self.editor.on_did_change_instances.listenSignal(self, readinessInstancesChanged);
        self.refreshReadiness();
    }

    pub fn detachReadiness(self: *TerminalService) void {
        if (self.readiness_group_subscription) |subscription| subscription.dispose();
        self.readiness_group_subscription = null;
        if (self.readiness_editor_subscription) |subscription| subscription.dispose();
        self.readiness_editor_subscription = null;
        self.clearReadinessSources();
        if (self.readiness_pty_host_registration) |registration| {
            if (self.readiness_loop) |loop| loop.unregisterFd(registration);
            self.readiness_pty_host_registration = null;
            self.readiness_pty_host_fd = null;
        }
        self.readiness_loop = null;
    }

    fn readinessInstancesChanged(self: *TerminalService) !void {
        self.refreshReadiness();
    }

    fn clearReadinessSources(self: *TerminalService) void {
        for (self.readiness_sources.items) |source| {
            if (source.input_subscription) |subscription| subscription.dispose();
            if (self.readiness_loop) |loop| loop.unregisterFd(source.registration);
            self.allocator.destroy(source);
        }
        self.readiness_sources.clearRetainingCapacity();
    }

    fn refreshReadiness(self: *TerminalService) void {
        if (comptime builtin.os.tag == .windows) return;
        const loop = self.readiness_loop orelse return;
        self.clearReadinessSources();
        for (0..self.instanceCount()) |index| {
            const instance = self.instanceAt(index) orelse continue;
            if (instance.fd()) |fd| self.registerOutputSource(loop, instance, fd) catch |err| {
                self.failure = err;
            };
            if (instance.nativeExitFd()) |exit_fd| self.registerExitSource(loop, instance, exit_fd) catch |err| {
                self.failure = err;
            };
        }
        if (self.options.pty_host) |host| {
            const current_fd = host.fd();
            if (current_fd != self.readiness_pty_host_fd) {
                if (self.readiness_pty_host_registration) |registration| loop.unregisterFd(registration);
                self.readiness_pty_host_registration = null;
                self.readiness_pty_host_fd = current_fd;
                if (current_fd) |fd| {
                    self.readiness_pty_host_registration = loop.registerFd(@intCast(fd), std.posix.POLL.IN, self, readinessPtyHost) catch |err| blk: {
                        self.failure = err;
                        break :blk null;
                    };
                }
            }
        }
    }

    fn readinessPtyHost(context: *anyopaque, _: i16) void {
        const self: *TerminalService = @ptrCast(@alignCast(context));
        self.pollPtyHost();
    }

    /// Reads one pty-host transport frame and distributes output/exit state to
    /// the active terminal instances. Windows keeps using the host loop's
    /// deadline polling path because its named-pipe handle is not pollable.
    pub fn pollPtyHost(self: *TerminalService) void {
        const host = self.options.pty_host orelse return;
        if (!host.isStarted()) return;
        const polled = host.poll() catch |err| {
            self.failure = err;
            return;
        };
        if (!polled) {
            self.failure = error.PtyHostClosed;
            return;
        }
        var changed = false;
        var index: usize = 0;
        while (index < self.instanceCount()) {
            const instance = self.instanceAt(index).?;
            changed = (instance.feedOutput() catch false) or changed;
            if (instance.hostExitReady()) {
                instance.onProcessExit();
                if (self.getInstanceFromId(instance.id)) |exited| {
                    if (self.options.exit_handler) |handler| handler.callback(handler.context, exited.id);
                }
                // A reusable task terminal stays mounted with its host exit
                // state intact; otherwise removal shifts the next instance into
                // this index and it must be checked.
                if (index < self.instanceCount() and self.instanceAt(index).? == instance) index += 1;
                continue;
            }
            index += 1;
        }
        if (changed) self.on_did_change_output.fire({}) catch {};
    }

    fn registerOutputSource(self: *TerminalService, loop: *ui.HostLoop, instance: *TerminalInstance, fd: std.posix.fd_t) !void {
        const source = try self.allocator.create(ReadinessSource);
        errdefer self.allocator.destroy(source);
        source.* = .{
            .service = self,
            .instance = instance,
            .kind = .output,
            .registration = undefined,
        };
        var events: i16 = std.posix.POLL.IN;
        if (instance.hasPendingWrite()) events |= std.posix.POLL.OUT;
        source.registration = try loop.registerFd(fd, events, source, readinessOutput);
        errdefer loop.unregisterFd(source.registration);
        if (instance.onDidInputData) |*emitter| {
            source.input_subscription = try emitter.listenSignal(source, readinessInputData);
        }
        try self.readiness_sources.append(self.allocator, source);
    }

    fn registerExitSource(self: *TerminalService, loop: *ui.HostLoop, instance: *TerminalInstance, fd: std.posix.fd_t) !void {
        const source = try self.allocator.create(ReadinessSource);
        errdefer self.allocator.destroy(source);
        source.* = .{
            .service = self,
            .instance = instance,
            .kind = .exit,
            .registration = undefined,
        };
        source.registration = try loop.registerFd(fd, std.posix.POLL.IN, source, readinessExit);
        errdefer loop.unregisterFd(source.registration);
        try self.readiness_sources.append(self.allocator, source);
    }

    fn readinessInputData(context: *ReadinessSource) !void {
        const source = context;
        if (source.kind != .output) return;
        const loop = source.service.readiness_loop orelse return;
        var events: i16 = std.posix.POLL.IN;
        if (source.instance.hasPendingWrite()) events |= std.posix.POLL.OUT;
        loop.updateFd(source.registration, events);
    }

    fn readinessOutput(context: *anyopaque, revents: i16) void {
        const source: *ReadinessSource = @ptrCast(@alignCast(context));
        const service = source.service;
        const instance = source.instance;
        if (revents & std.posix.POLL.OUT != 0) instance.flushInput();
        if (revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) return;
        const changed = instance.feedOutput() catch |err| {
            service.failure = err;
            return;
        };
        if (changed) service.on_did_change_output.fire({}) catch {};
    }

    fn readinessExit(context: *anyopaque, _: i16) void {
        const source: *ReadinessSource = @ptrCast(@alignCast(context));
        const service = source.service;
        const id = source.instance.id;
        if (service.getInstanceFromId(id) == null) return;
        source.instance.onProcessExit();
        if (service.getInstanceFromId(id) != null) {
            if (service.options.exit_handler) |handler| handler.callback(handler.context, id);
            service.on_did_change_output.fire({}) catch {};
        }
    }

    fn buildEnvironment(self: *TerminalService, scratch: Allocator) ![]pty.EnvVar {
        var env: std.array_list.Managed(pty.EnvVar) = .init(scratch);
        try env.append(.{ .key = "TERM", .value = "xterm-256color" });
        try env.append(.{ .key = "COLORTERM", .value = "truecolor" });
        try env.append(.{ .key = "TERM_PROGRAM", .value = "vscode" });
        try env.append(.{ .key = "TERM_PROGRAM_VERSION", .value = "1.147.0" });
        if (self.options.configuration) |configuration| {
            const section = terminal.envSettingId(terminal.currentOperatingSystem());
            if (configuration.getValue(section, .{})) |value| {
                if (value.* == .object) {
                    var it = value.object.iterator();
                    while (it.next()) |entry| {
                        switch (entry.value_ptr.*) {
                            .string => |text| try env.append(.{
                                .key = entry.key_ptr.*,
                                .value = text,
                            }),
                            .null => try env.append(.{
                                .key = entry.key_ptr.*,
                                .value = null,
                            }),
                            else => {},
                        }
                    }
                }
            }
        }
        return env.toOwnedSlice();
    }
};

fn cloneConfig(arena: Allocator, config: configuration_mod.Config) !configuration_mod.Config {
    var result = config;
    result.title = try arena.dupe(u8, config.title);
    result.description = try arena.dupe(u8, config.description);
    result.separator = try arena.dupe(u8, config.separator);
    result.cursor_style = try arena.dupe(u8, config.cursor_style);
    result.cursor_style_inactive = try arena.dupe(u8, config.cursor_style_inactive);
    result.default_location = try arena.dupe(u8, config.default_location);
    if (config.cwd) |cwd| result.cwd = try arena.dupe(u8, cwd);
    if (config.default_profile_name) |name| result.default_profile_name = try arena.dupe(u8, name);
    return result;
}

fn resolveCwd(allocator: Allocator, workspace_root: ?[]const u8, configured: ?[]const u8) !?[]u8 {
    if (configured) |value| {
        if (std.fs.path.isAbsolute(value)) return try allocator.dupe(u8, value);
        if (workspace_root) |root| return try std.fs.path.join(allocator, &.{ root, value });
    }
    if (workspace_root) |root| return try allocator.dupe(u8, root);
    return null;
}

fn lookupEnvironment(a: Allocator, name: []const u8) !?[]const u8 {
    const key = try a.allocSentinel(u8, name.len, 0);
    @memcpy(key, name);
    return if (std.c.getenv(key)) |raw| std.mem.span(raw) else null;
}

fn resolveExecutable(a: Allocator, io: Io, name: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(name)) return name;
    if (std.mem.indexOfScalar(u8, name, std.fs.path.sep) != null) return std.Io.Dir.cwd().realPathFileAlloc(io, name, a);
    const raw = std.c.getenv("PATH") orelse return error.TerminalShellNotFound;
    const path = std.mem.span(raw);
    var dirs = std.mem.splitScalar(u8, path, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        const candidate = try std.fs.path.join(a, &.{ dir, name });
        if (std.Io.Dir.cwd().access(io, candidate, .{})) |_| return candidate else |_| {}
        if (terminal.is_windows and std.fs.path.extension(name).len == 0) {
            const executable = try std.fmt.allocPrint(a, "{s}.exe", .{candidate});
            if (std.Io.Dir.cwd().access(io, executable, .{})) |_| return executable else |_| {}
        }
    }
    return error.TerminalShellNotFound;
}

fn shellFromEnvironment() ?[]const u8 {
    const raw = std.c.getenv(if (terminal.is_windows) "COMSPEC" else "SHELL") orelse return null;
    return std.mem.span(raw);
}

test "TerminalService: configured cwd resolution" {
    const allocator = std.testing.allocator;
    const absolute = try resolveCwd(allocator, "/workspace", "/tmp");
    defer allocator.free(absolute.?);
    try std.testing.expectEqualStrings("/tmp", absolute.?);

    const relative = try resolveCwd(allocator, "/workspace", "sub");
    defer allocator.free(relative.?);
    const expected_relative = try std.fs.path.join(allocator, &.{ "/workspace", "sub" });
    defer allocator.free(expected_relative);
    try std.testing.expectEqualStrings(expected_relative, relative.?);

    const fallback = try resolveCwd(allocator, "/workspace", null);
    defer allocator.free(fallback.?);
    try std.testing.expectEqualStrings("/workspace", fallback.?);
}

test "TerminalService: a reused task resolves its executable and workspace cwd again" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const cwd = try tmp.dir.realPathFileAlloc(io, "sub", allocator);
    defer allocator.free(cwd);
    const service = try TerminalService.init(allocator, io, .{ .workspace_root = root });
    defer service.deinit();
    const config: LaunchConfig = .{
        .shell = if (terminal.is_windows) "cmd.exe" else "sh",
        .args = if (terminal.is_windows) &.{ "/c", "exit 0" } else &.{ "-c", "exit 0" },
    };
    const instance = try service.createExtensionTerminal(config);
    try std.testing.expect(instance.waitForExit(5000));
    instance.onProcessExit();
    try std.testing.expectEqual(@as(?i32, 0), instance.exit.?.code);
    for ([_]?[]const u8{ null, "sub" }) |dir| {
        var next = config;
        next.cwd = dir;
        const reused = (try service.reuseTaskTerminal(instance.id, next)).?;
        try std.testing.expect(reused == instance);
        try std.testing.expect(reused.waitForExit(5000));
        reused.onProcessExit();
        try std.testing.expectEqual(@as(?i32, 0), reused.exit.?.code);
        try std.testing.expect(std.fs.path.isAbsolute(reused.shell_path));
        try std.testing.expectEqualStrings(if (dir == null) root else cwd, reused.initial_cwd.?);
    }
}
