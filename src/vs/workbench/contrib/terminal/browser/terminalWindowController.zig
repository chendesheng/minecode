// Window-level terminal controller adapting `terminalService.ts`,
// `terminalView.ts` and `terminalActions.ts` to the terminal workbench
// boundary. Owns the lazy TerminalService, PtyHostService, TerminalTabbedView,
// TerminalContextKeysHandler, terminal suggest registration, action services,
// readiness attachment, and terminal key/mouse/paste routing through a narrow
// Host contract.
// The terminal view exists before its lazy service so body visibility runs
// TerminalViewPane._initializeTerminal. Local process support and the
// connection state are synchronous in this port, so the connection-change
// retry path is omitted; persistent terminal sessions are not restored.
const std = @import("std");
const Readiness = @import("../../../../platform/terminal/node/ptyHostService.zig").Readiness;
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Queue = @import("../../../../base/common/windowDispatch.zig").Queue;
const configuration_mod = @import("../../../services/configuration/browser/configurationService.zig");
const ConfigurationService = configuration_mod.ConfigurationService;
const configuration_common = @import("../../../../platform/configuration/common/configuration.zig");
const context_key_mod = @import("../../../../platform/contextkey/common/contextkey.zig");
const dialogs_mod = @import("../../../../platform/dialogs/common/dialogs.zig");
const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const clipboard_common = @import("../../../../platform/clipboard/common/clipboardService.zig");
const terminal_renderer = @import("terminalRenderer.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");
const QuickInputService = @import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const terminal_platform = @import("../../../../platform/terminal/common/terminal.zig");
const PtyHostService = @import("../../../../platform/terminal/node/ptyHostService.zig").PtyHostService;
const pty_mod = @import("../../../../platform/terminal/node/pty.zig");
const CommandRegistry = @import("../../../browser/commands.zig").CommandRegistry;
const InstantiationService = @import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;
const QuickAccessService = @import("../../quickaccess/browser/quickAccess.zig").QuickAccessService;
const Layout = @import("../../../browser/layout.zig").Layout;
const layout_service_mod = @import("../../../services/layout/browser/layoutService.zig");
const PanelPart = @import("../../../browser/parts/panel/panelPart.zig").PanelPart;
const Tab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
const GroupPane = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(GroupPane);
const CloseEditorContext = EditorPart.CloseContext;
const workspace_context = @import("../../../services/workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const terminal_service_mod = @import("terminalService.zig");
const TerminalService = terminal_service_mod.TerminalService;
const TerminalInstance = terminal_service_mod.TerminalInstance;
const terminal_configuration = @import("../common/terminalConfiguration.zig");
const terminal_actions = @import("terminalActions.zig");
const terminal_panel = @import("terminalTabbedView.zig");
const TerminalEditorInput = @import("terminalEditorInput.zig").TerminalEditorInput;
const TerminalContextKeysHandler = @import("terminalContextKeys.zig").TerminalContextKeysHandler;
const terminal_suggest = @import("../../terminalContrib/suggest/browser/terminal.suggest.contribution.zig");

pub const TERMINAL_CONTAINER_ID = @import("terminal.contribution.zig").container_id;
pub const defaults_json = terminal_configuration.defaults_json;

pub const Host = struct {
    context: *anyopaque,
    allocator: Allocator,
    io: Io,
    window_events: *Queue,
    configuration: *?*ConfigurationService,
    panel_part: *PanelPart,
    lists: *list_service.ListService,
    surface: *ui.Window,
    // The list mounts before the editor part and workspace are created.
    part: *const *EditorPart,
    workspace: *const *WorkspaceContextService,
    configuration_api: *const configuration_common.IConfigurationService,
    layout: *Layout,
    layout_api: *const layout_service_mod.IWorkbenchLayoutService,
    dialogs: *const dialogs_mod.IDialogService,
    context_menu: *const context_menus.IContextMenuService,
    clipboard_api: *const clipboard_common.IClipboardService,
    tab_focus: *const @import("../../../../editor/browser/config/tabFocus.zig").TabFocus,
    views: *const @import("../../../services/views/common/viewsService.zig").IViewsService,
    update_part_focus: *const fn (*anyopaque) anyerror!void,
    report_error: *const fn (*anyopaque, anyerror) void,
    keybindings: *@import("../../../services/keybinding/browser/keybindingService.zig").WindowKeybindings,
};

pub const Controller = struct {
    pub const ID = TERMINAL_CONTAINER_ID;

    host: Host,
    quick_input: *QuickInputService = undefined,
    service: ?*TerminalService = null,
    pty_host: ?*PtyHostService = null,
    pty_host_enabled: bool = false,
    tabbed_view: terminal_panel.TerminalTabbedView = .{},
    action_services: terminal_actions.TerminalActionServices = undefined,
    context_keys: TerminalContextKeysHandler = undefined,
    context_keys_initialized: bool = false,
    configuration: @import("terminalConfigurationService.zig").TerminalConfigurationService = .{},
    suggest: terminal_suggest.Registration = undefined,
    view_visible: bool = false,
    is_initialized: bool = false,
    is_terminal_being_created: bool = false,
    instances_subscription: ?SignalSubscription = null,
    focus_subscription: ?SignalSubscription = null,
    output_subscription: ?SignalSubscription = null,
    workspace_listener: ?SignalSubscription = null,
    readiness: ?Readiness = null,
    cell_width_px: u16 = 0,
    cell_height_px: u16 = 0,

    pub fn initInPlace(self: *Controller, host: Host, pty_host_enabled: bool) !void {
        self.* = .{
            .host = host,
            .pty_host_enabled = pty_host_enabled,
            .tabbed_view = .{ .on_list_focus = .{ .context = self, .changed = onListFocus } },
            .suggest = .{
                .service = .init(host.allocator),
                .quick_access = undefined,
                .host = .{
                    .context = self,
                    .focused = focusedForSuggest,
                    .request_render = requestRenderForSuggest,
                },
            },
        };
        errdefer self.suggest.service.deinit();
        const configuration = host.configuration.* orelse return error.ConfigurationNotInitialized;
        try self.setConfiguration(configuration);
        self.workspace_listener = try self.host.workspace.*.on_did_change_workspace_folders.listenDisposable(self, onWorkspaceChanged);
    }

    pub fn initServices(self: *Controller, close_context: CloseEditorContext) void {
        self.action_services = self.buildActionServices(close_context);
        self.tabbed_view.host = self.mouseHost();
    }

    pub fn attachList(self: *Controller) !void {
        try self.tabbed_view.attachList(self.host.lists);
    }

    pub fn attachQuickAccess(self: *Controller, quick_access: *QuickAccessService, commands: *CommandRegistry, instantiation: *InstantiationService) !void {
        self.quick_input = quick_access.inputService();
        self.suggest.quick_access = quick_access;
        try self.suggest.registerCommand(commands, instantiation);
    }

    pub fn initContextKeys(self: *Controller, keys: context_key_mod.IContextKeyService) !void {
        try self.context_keys.init(
            keys,
            self.host.part.*,
            self.host.panel_part,
            self.host.layout_api.*,
        );
        self.context_keys_initialized = true;
        errdefer {
            self.context_keys.deinit();
            self.context_keys_initialized = false;
        }
        if (self.service) |service| try self.context_keys.attach(service);
    }

    pub fn disposeListeners(self: *Controller) void {
        if (self.workspace_listener) |listener| listener.dispose();
        self.workspace_listener = null;
        if (self.instances_subscription) |sub| sub.dispose();
        self.instances_subscription = null;
        if (self.focus_subscription) |sub| sub.dispose();
        self.focus_subscription = null;
        if (self.output_subscription) |sub| sub.dispose();
        self.output_subscription = null;
        self.tabbed_view.on_list_focus = null;
        if (self.context_keys_initialized) {
            self.context_keys.deinit();
            self.context_keys_initialized = false;
        }
    }

    pub fn beginShutdownPtyHost(self: *Controller) void {
        if (self.pty_host) |host| host.beginShutdown();
    }

    pub fn deinit(self: *Controller) void {
        self.detachReadiness();
        self.tabbed_view.deinit(self.host.allocator);
        if (self.service) |service| {
            service.deinit();
            self.service = null;
        }
        self.suggest.service.deinit();
        if (self.pty_host) |host| {
            host.deinit();
            self.pty_host = null;
        }
    }

    pub fn attachReadiness(self: *Controller, target: Readiness) !void {
        self.detachReadiness();
        if (self.service) |service| try service.attachReadiness(target);
        self.readiness = target;
    }

    pub fn detachReadiness(self: *Controller) void {
        if (self.service) |service| service.detachReadiness();
        self.readiness = null;
    }

    pub fn detachReadinessIf(self: *Controller, context: *anyopaque) void {
        const target = self.readiness orelse return;
        if (target.loop.context == context) self.detachReadiness();
    }

    pub fn clearConfiguration(self: *Controller) void {
        self.configuration.detach();
        if (self.service) |service| service.options.configuration = null;
    }

    pub fn setConfiguration(self: *Controller, config: *ConfigurationService) !void {
        try self.configuration.attach(config);
        if (self.service) |service| service.options.configuration = config;
    }

    fn workspaceRoot(self: *const Controller) ?[]const u8 {
        const folders = self.host.workspace.*.getWorkspace().folders.items;
        return if (folders.len > 0) folders[0].resource else null;
    }

    pub fn syncWorkspace(self: *Controller) void {
        if (self.service) |service| {
            service.options.workspace_root = self.workspaceRoot();
            service.options.multi_root = self.host.workspace.*.getWorkspace().folders.items.len > 1;
        }
    }

    fn onWorkspaceChanged(_: workspace_context.WorkspaceFoldersChangeEvent, self: *Controller) !void {
        self.syncWorkspace();
    }

    pub fn syncFocusedInstance(self: *Controller, blocked: bool) void {
        if (self.service) |service| {
            const focused = if (blocked) null else self.focusedTerminal();
            _ = service.setFocusedInstance(focused);
            // TerminalInstance._setFocus projects the scoped key of the
            // instance receiving input. A modal surface blurs the terminal.
            if (self.context_keys_initialized) self.context_keys.focus.set(.{ .boolean = focused != null });
            if (!blocked and self.host.panel_part.hasCompositeFocus(TERMINAL_CONTAINER_ID) and self.panelActive()) self.tabbed_view.focusActive();
        }
    }

    pub fn skipsShell(self: *Controller, command_id: []const u8) bool {
        return self.configuration.shouldCommandSkipShell(command_id) and (self.suggest.skipsShell(command_id, self.host.configuration.*) orelse true);
    }

    pub fn terminalVisible(self: *const Controller) bool {
        if (!self.panelActive()) return false;
        return self.service != null and self.service.?.count() > 0;
    }

    pub fn panelActive(self: *const Controller) bool {
        const panel = self.host.panel_part;
        return panel.isVisible() and std.mem.eql(u8, panel.pane.active_id orelse return false, TERMINAL_CONTAINER_ID);
    }

    pub fn focusedTerminal(self: *const Controller) ?*TerminalInstance {
        if (self.host.panel_part.hasCompositeFocus(TERMINAL_CONTAINER_ID) and self.terminalVisible()) {
            return self.tabbed_view.focusedInstance(self.service.?);
        }
        if (!self.host.part.*.editor_focused) return null;
        const pane = self.host.part.*.activeView() orelse return null;
        const tab = pane.activeTab() orelse return null;
        return TerminalEditorInput.instanceOf(tab.input);
    }

    pub fn count(self: *const Controller) usize {
        const service = self.service orelse return 0;
        return service.instanceCount();
    }

    /// Called when the native window's TIOCGWINSZ cell metrics change. The
    /// service keeps them for future spawns and updates existing ptys.
    pub fn setCellPixelSize(self: *Controller, width_px: u16, height_px: u16) void {
        if (width_px == 0 or height_px == 0) return;
        self.cell_width_px = width_px;
        self.cell_height_px = height_px;
        if (self.service) |service| service.setCellPixelSize(width_px, height_px);
    }

    pub fn ensureService(self: *Controller) !*TerminalService {
        if (self.service) |service| return service;
        if (self.pty_host == null and self.pty_host_enabled) {
            self.pty_host = try PtyHostService.initLazy(self.host.allocator, self.host.io);
        }
        const service = try TerminalService.init(self.host.allocator, self.host.io, .{
            .workspace_root = self.workspaceRoot(),
            .window = self.host.window_events,
            .exit_handler = .{ .context = self, .callback = onNativeTerminalExit },
            .configuration = self.host.configuration.*,
            .multi_root = self.host.workspace.*.getWorkspace().folders.items.len > 1,
            .pty_host = self.pty_host,
        });
        try self.attachService(service);
        if (self.readiness) |target| try service.attachReadiness(target);
        return service;
    }

    pub fn attachService(self: *Controller, service: *TerminalService) !void {
        errdefer service.deinit();
        if (self.cell_width_px != 0 and self.cell_height_px != 0) service.setCellPixelSize(self.cell_width_px, self.cell_height_px);
        try self.suggest.register(self.host.allocator, &service.contributions);
        service.options.configuration_api = self.host.configuration_api.*;
        self.instances_subscription = try service.group.on_did_change_instances.listenSignal(self, onInstancesChanged);
        errdefer {
            self.instances_subscription.?.dispose();
            self.instances_subscription = null;
        }
        self.focus_subscription = try service.group.on_did_change_active_instance.listenSignal(self, onActiveInstanceChanged);
        errdefer {
            self.focus_subscription.?.dispose();
            self.focus_subscription = null;
        }
        self.output_subscription = try service.on_did_change_output.listenSignal(self, onOutputChanged);
        errdefer {
            self.output_subscription.?.dispose();
            self.output_subscription = null;
        }
        if (self.context_keys_initialized) try self.context_keys.attach(service);
        self.configuration.images_listener = .{ .context = service, .changed = onImagesConfigurationChanged };
        service.options.keyboard = .{
            .context = self,
            .configuration = &self.configuration,
            .tab_focus = self.host.tab_focus,
            .keybindings = keybindings,
            .skips_shell = skipsShellForInstance,
            .report_error = reportError,
        };
        for (0..service.instanceCount()) |index| service.instanceAt(index).?.keyboard = service.options.keyboard;
        self.service = service;
        self.tabbed_view.service = service;
        self.host.panel_part.pane.onBodyChanged(TERMINAL_CONTAINER_ID);
    }

    fn keybindings(context: *anyopaque) !*@import("../../../services/keybinding/browser/keybindingService.zig").KeybindingService {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.host.keybindings.get();
    }

    fn reportError(context: *anyopaque, err: anyerror) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.host.report_error(self.host.context, err);
    }

    fn onImagesConfigurationChanged(context: *anyopaque, enabled: ?bool) void {
        const service: *TerminalService = @ptrCast(@alignCast(context));
        service.setImagesEnabled(enabled);
    }

    fn skipsShellForInstance(context: *anyopaque, command_id: []const u8) bool {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.skipsShell(command_id);
    }

    // TerminalGroupService.showPanel. The terminal has one merged
    // panel view. Opening an already visible composite also lays out
    // newly added instances before the next input report.
    fn showPanel(self: *Controller, focus: bool) !void {
        _ = try self.host.views.openView(Controller, focus);
    }

    fn hidePanel(self: *Controller) void {
        self.host.views.closeView(TERMINAL_CONTAINER_ID) catch |err| self.host.report_error(self.host.context, err);
    }

    pub fn showTerminal(self: *Controller) !void {
        self.tabbed_view.setListFocused(false);
        try self.showPanel(true);
        self.revealActiveTab();
    }

    // Port of TerminalViewPane._initializeTerminal. The view initializes
    // when its body becomes visible and creates a panel terminal when no
    // group exists. Local process support and the connection state are
    // synchronous in this port, so the connection-state retry path is not
    // needed; persistent session restoration is not ported.
    fn initializeTerminal(self: *Controller, check_restored_terminals: bool) void {
        if (!self.view_visible or !pty_mod.is_supported) return;
        const was_initialized = self.is_initialized;
        self.is_initialized = true;

        var hide_on_startup: terminal_configuration.Config.HideOnStartup = .never;
        if (!was_initialized) {
            hide_on_startup = self.terminalConfig().hide_on_startup;
            if (hide_on_startup == .always) self.hidePanel();
        }

        const groups_empty = if (self.service) |service| service.group.groupCount() == 0 else true;
        const restored_group_count: usize = 0;
        var should_create = groups_empty;
        if (check_restored_terminals) should_create = should_create and restored_group_count == 0;
        if (!should_create) return;

        if (!was_initialized) {
            switch (hide_on_startup) {
                .never => self.createPanelTerminal(),
                .whenEmpty => if (restored_group_count == 0) self.hidePanel(),
                .always => {},
            }
            return;
        }
        if (!self.is_terminal_being_created) self.createPanelTerminal();
    }

    fn createPanelTerminal(self: *Controller) void {
        if (self.is_terminal_being_created) return;
        self.is_terminal_being_created = true;
        defer self.is_terminal_being_created = false;
        const service = self.ensureService() catch |err| {
            self.host.report_error(self.host.context, err);
            return;
        };
        if (service.group.groupCount() != 0) return;
        _ = service.create() catch |err| self.host.report_error(self.host.context, err);
    }

    pub fn toggleTerminal(self: *Controller) !void {
        try self.action_services.run(.toggle);
    }

    pub fn newTerminal(self: *Controller) !void {
        try self.action_services.run(.new);
    }

    pub fn launchProcess(self: *Controller, name: []const u8, executable: []const u8, args: []const []const u8, cwd: ?[]const u8) !*TerminalInstance {
        return self.action_services.launchProcess(name, executable, args, cwd);
    }

    pub fn newPanelTerminal(self: *Controller) !void {
        try self.action_services.newPanelTerminal();
    }

    pub fn openEditorWithProfile(self: *Controller, profile: terminal_platform.ITerminalProfile) !void {
        const pane = self.host.part.*.activeView() orelse return error.GroupPaneMissing;
        const service = try self.ensureService();
        _ = try service.createEditorWithProfile(pane, profile, true);
        self.revealEditor();
    }

    /// TerminalEditorInput.copy creates an independent instance. The
    /// terminal service also mounts its persistent pane in the target group.
    pub fn editorCopy(self: *Controller) GroupPane.CopyEditorHost.Terminal {
        return .{ .context = self, .copy = copyEditor };
    }

    fn copyEditor(context: *anyopaque, pane: *GroupPane, source: *@import("../../../common/editor/editorInput.zig").EditorInput) !*Tab {
        const self: *Controller = @ptrCast(@alignCast(context));
        const parent = TerminalEditorInput.instanceOf(source) orelse return error.SplitUnsupported;
        const service = try self.ensureService();
        const tab = try service.createEditor(pane, parent);
        self.revealEditor();
        return tab;
    }

    pub fn revealEditorMoved(self: *Controller, moved: bool) !void {
        if (moved) {
            if (self.service.?.count() == 0 and self.panelActive()) self.hidePanel();
        }
        self.revealEditor();
    }

    pub fn editorTabActions(self: *Controller) @import("../../../browser/parts/editor/editorTabsControl.zig").TerminalTabActions {
        return .{
            .context = self,
            .panel_rect = terminalPanelRect,
            .move_to_panel = moveEditorToPanel,
            .rename = renameEditor,
        };
    }

    fn terminalPanelRect(context: *anyopaque) ?ui.Rect {
        const self: *Controller = @ptrCast(@alignCast(context));
        return if (self.panelActive()) self.panelRect() else null;
    }

    fn moveEditorToPanel(context: *anyopaque, pane: *GroupPane, tab: *Tab) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        try self.moveToPanel(pane, tab);
    }

    fn renameEditor(context: *anyopaque, tab: *Tab) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (TerminalEditorInput.instanceOf(tab.input)) |instance| try self.showRename(instance);
    }

    pub fn moveToPanel(self: *Controller, pane: *GroupPane, tab: *Tab) !void {
        if (tab.terminal_control == null) return;
        const service = self.service orelse return;
        try service.moveToTerminalView(pane, tab, self.action_services.close_context);
        try self.showTerminal();
    }

    pub fn revealTerminal(self: *Controller, id: usize, preserve_focus: bool) !void {
        const service = self.service orelse return;
        if (try service.showInstance(id)) {
            self.tabbed_view.setListFocused(false);
            try self.showPanel(!preserve_focus);
            self.revealActiveTab();
            return;
        }
        for (self.host.part.*.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                try pane.activateTab(tab);
                pane.group.service.activateGroup(pane.group);
                self.host.layout_api.layout();
                if (!preserve_focus) self.host.layout_api.focusPart(.editor);
                return;
            }
        }
    }

    pub fn hideExtensionTerminal(self: *Controller, id: usize) void {
        const service = self.service orelse return;
        if (service.active()) |instance| {
            if (instance.id == id and self.panelActive()) self.hidePanel();
        }
    }

    pub fn disposeInstance(self: *Controller, id: usize, reason: terminal_platform.TerminalExitReason) !void {
        const service = self.service orelse return;
        if (service.disposePanelInstance(id, reason)) return self.onPanelTerminalsRemoved(service);
        for (self.host.part.*.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                instance.exit_reason = reason;
                return self.action_services.close_context.closeTab(pane, tab);
            }
        }
    }

    pub fn killTerminal(self: *Controller) !void {
        try self.action_services.run(.kill);
    }

    pub fn killPanelTerminal(self: *Controller, index: usize) !void {
        const service = self.service orelse return;
        service.kill(index);
        try self.onPanelTerminalsRemoved(service);
    }

    pub fn onPanelTerminalsRemoved(self: *Controller, service: *TerminalService) !void {
        if (service.count() == 0) {
            if (self.panelActive() and self.terminalConfig().hide_on_last_closed) self.hidePanel();
        }
        self.host.layout_api.layout();
        self.revealActiveTab();
    }

    pub fn showRename(self: *Controller, instance: *TerminalInstance) !void {
        const service = self.service orelse return;
        try terminal_actions.showRenamePicker(service, self.quick_input, instance);
    }

    pub fn disposeExitedTerminal(self: *Controller, instance: *TerminalInstance) !void {
        const service = self.service orelse return;
        const exit = instance.exit orelse return;
        reportTerminalExit(exit);
        if (instance.reuse_on_exit and instance.exit_reason == .process) {
            if (instance.show_reuse_message and !instance.reuse_message_shown) {
                instance.emulator.feed("\r\nTerminal will be reused by tasks, press any key to close it.\r\n");
                instance.reuse_message_shown = true;
            }
            return;
        }
        if (service.disposeBackgroundInstance(instance.id, .process)) return;
        for (service.group.instances.items, 0..) |candidate, index| {
            if (candidate == instance) return self.killPanelTerminal(index);
        }
        for (self.host.part.*.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (TerminalEditorInput.instanceOf(tab.input) == instance) {
                    return self.action_services.close_context.closeTab(pane, tab);
                }
            }
        }
    }

    const composite = @import("../../../browser/parts/paneCompositePart.zig");

    pub fn compositeBody(self: *Controller) composite.CompositeBody {
        return .{
            .context = self,
            .single_view = .{ .id = ID, .context = self, .get = getView, .set_visible = setBodyVisible },
            .handles_pointer_focus = true,
            .mount = mountBody,
            .focus = focusBody,
            .unmount = unmountBody,
            .layout_controls = layoutControls,
            .layout = layoutBody,
            .toolbar_width = toolbarWidth,
        };
    }

    fn mountBody(context: *anyopaque, parent: *ui.Node) !void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.tabbed_view.service = self.service;
        try self.tabbed_view.mount(parent);
    }

    fn focusBody(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (self.view_visible) self.initializeTerminal(false);
        self.tabbed_view.focusActive();
    }

    fn unmountBody(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.tabbed_view.unmount();
    }

    fn toolbarWidth(context: *anyopaque, rect: ui.Rect) usize {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.tabbed_view.toolbarWidth(rect, self.service orelse return 0);
    }

    fn getView(context: *anyopaque) ?*anyopaque {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self;
    }

    fn layoutBody(context: *anyopaque, parent: *ui.Node, options: composite.CompositeLayout) !bool {
        const self: *Controller = @ptrCast(@alignCast(context));
        const service = self.service orelse return false;
        const title = options.title orelse return false;
        try self.tabbed_view.render(parent, service, title.rect, title.end, title.actions_start, options.palette);
        return true;
    }

    fn panelRect(self: *const Controller) ui.Rect {
        // Use the same inner bounds as PanelPart's title and body. The
        // outer grid rectangle includes the glyph border on some terminals.
        const geometry = self.host.layout.terminal_geometry orelse return .{};
        return geometry.panelRect();
    }

    fn setBodyVisible(context: *anyopaque, visible: bool) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.view_visible = visible;
        if (visible) {
            self.initializeTerminal(false);
        } else {
            self.tabbed_view.cancelDrag();
        }
    }

    fn onInstancesChanged(self: *Controller) !void {
        if (!self.terminalVisible()) self.tabbed_view.cancelDrag();
        if (self.panelActive()) self.host.panel_part.pane.onBodyChanged(ID);
    }

    // TerminalView.layoutBody receives the inner panel rect, excluding
    // glyph borders. Resize before paint so pointer targets and PTYs agree.
    fn layoutControls(context: *anyopaque, parent: *ui.Node, _: ui.Rect, options: composite.CompositeLayout) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        const service = self.service orelse return;
        const title = options.title orelse return;
        self.tabbed_view.layoutDom(parent, service, title.rect, title.end, title.actions_start, options.palette, false) catch |err| reportError(self, err);
    }

    pub fn mouseHost(self: *Controller) terminal_panel.TerminalTabbedView.MouseHost {
        return .{
            .context = self,
            .pointer = &self.host.surface.pointer,
            .actions = &self.action_services,
            .menus = self.host.context_menu.*,
            .sync_size = struct {
                fn resize(ctx: *anyopaque) void {
                    const controller: *Controller = @ptrCast(@alignCast(ctx));
                    controller.host.panel_part.pane.onBodyChanged(ID);
                }
            }.resize,
            .report_mouse = struct {
                fn send(ctx: *anyopaque, index: usize, rect: ui.Rect, event: *const ui.MouseEvent) bool {
                    const controller: *Controller = @ptrCast(@alignCast(ctx));
                    const service = controller.service orelse return false;
                    const instance = service.at(index) orelse return false;
                    controller.host.surface.pointer = terminal_renderer.pointerFor(&instance.emulator);
                    instance.handleMouseEvent(rect, event);
                    return true;
                }
            }.send,
        };
    }

    fn buildActionServices(self: *Controller, close_context: CloseEditorContext) terminal_actions.TerminalActionServices {
        const Adapter = struct {
            fn get(context: *anyopaque) *Controller {
                return @ptrCast(@alignCast(context));
            }
            fn ensureServiceFn(context: *anyopaque) !*TerminalService {
                return get(context).ensureService();
            }
            fn revealPanel(context: *anyopaque) !void {
                try get(context).showTerminal();
            }
            fn revealEditorFn(context: *anyopaque, moved: bool) !void {
                try get(context).revealEditorMoved(moved);
            }
            fn hidePanelFn(context: *anyopaque) void {
                const c = get(context);
                c.hidePanel();
            }
            fn panelActiveFn(context: *anyopaque) bool {
                return get(context).panelActive();
            }
            fn panelRectFn(context: *anyopaque) ui.Rect {
                const c = get(context);
                return c.panelRect();
            }
            fn panelFocusedFn(context: *anyopaque) bool {
                const c = get(context);
                return c.host.panel_part.hasCompositeFocus(TERMINAL_CONTAINER_ID);
            }
            fn editorFocusedFn(context: *anyopaque) bool {
                const c = get(context);
                return c.host.part.*.editor_focused;
            }
            fn focusedTerminalFn(context: *anyopaque) ?*TerminalInstance {
                return get(context).focusedTerminal();
            }
            fn focusPanelFn(context: *anyopaque) void {
                const c = get(context);
                c.host.layout_api.focusPart(.panel);
            }
            fn panelInstancesRemoved(context: *anyopaque, service: *TerminalService) !void {
                try get(context).onPanelTerminalsRemoved(service);
            }
        };
        return .{
            .context = self,
            .slot = &self.service,
            .configuration = self.host.configuration,
            .configuration_api = self.host.configuration_api.*,
            .clipboard = self.host.clipboard_api.*,
            .menus = self.host.context_menu.*,
            .part = self.host.part.*,
            .tabbed_view = &self.tabbed_view,
            .input = self.quick_input,
            .dialogs = self.host.dialogs.*,
            .close_context = close_context,
            .ensure_service = Adapter.ensureServiceFn,
            .reveal_panel = Adapter.revealPanel,
            .reveal_editor = Adapter.revealEditorFn,
            .hide_panel = Adapter.hidePanelFn,
            .panel_active = Adapter.panelActiveFn,
            .panel_rect = Adapter.panelRectFn,
            .panel_focused = Adapter.panelFocusedFn,
            .editor_focused = Adapter.editorFocusedFn,
            .focused_terminal = Adapter.focusedTerminalFn,
            .focus_panel = Adapter.focusPanelFn,
            .layout_service = self.host.layout_api.*,
            .panel_instances_removed = Adapter.panelInstancesRemoved,
        };
    }

    fn revealEditor(self: *Controller) void {
        self.host.layout_api.layout();
        self.host.layout_api.focusPart(.editor);
    }

    fn revealActiveTab(self: *Controller) void {
        const service = self.service orelse return;
        self.tabbed_view.revealActive(service, self.panelRect());
    }

    fn terminalConfig(self: *const Controller) terminal_configuration.Config {
        return terminal_configuration.Config.load(self.host.configuration.*);
    }

    fn focusedForSuggest(context: *anyopaque) ?*TerminalInstance {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.focusedTerminal();
    }

    fn requestRenderForSuggest(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.host.surface.requestPresentation();
    }

    fn onListFocus(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.host.update_part_focus(self.host.context) catch {};
    }

    fn onActiveInstanceChanged(self: *Controller) !void {
        try self.host.update_part_focus(self.host.context);
    }

    fn onOutputChanged(self: *Controller) !void {
        self.host.surface.requestPresentation();
    }

    fn onNativeTerminalExit(context: *anyopaque, id: usize) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        const service = self.service orelse return;
        if (service.getInstanceFromId(id)) |instance| {
            self.disposeExitedTerminal(instance) catch |err|
                std.log.scoped(.terminal).warn("Could not dispose exited terminal: {s}", .{@errorName(err)});
        }
    }

    fn reportTerminalExit(exit: pty_mod.Exit) void {
        if (exit.code) |code| {
            if (code != 0) std.log.scoped(.terminal).warn("Terminal process exited with code {d}", .{code});
        }
        if (exit.signal) |number| std.log.scoped(.terminal).warn("Terminal process exited on signal {d}", .{number});
    }
};
