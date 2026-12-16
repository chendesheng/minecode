// Window-level terminal controller adapting `terminalService.ts`,
// `terminalViewPane.ts` and `terminalActions.ts` to the terminal workbench
// boundary. Owns the lazy TerminalService, PtyHostService, TerminalTabbedView,
// TerminalContextKeysHandler, terminal suggest registration, action services,
// readiness attachment, and terminal key/mouse/paste routing through a narrow
// Host contract.
const std = @import("std");
const builtin = @import("builtin");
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
const panel_part_mod = @import("../../../browser/parts/panel/panelPart.zig");
const Tab = @import("../../../browser/parts/editor/editorPane.zig").Tab;
const GroupPane = @import("../../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("../../../browser/parts/editor/editorPart.zig").EditorPart(GroupPane);
const CloseEditorHost = GroupPane.CloseHost;
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const terminal_service_mod = @import("terminalService.zig");
const TerminalService = terminal_service_mod.TerminalService;
const TerminalInstance = terminal_service_mod.TerminalInstance;
const terminal_configuration = @import("../common/terminalConfiguration.zig");
const terminal_common = @import("../common/terminal.zig");
const terminal_actions = @import("terminalActions.zig");
const terminal_panel = @import("terminalTabbedView.zig");
const terminal_input_mod = @import("terminalInput.zig");
const terminal_renderer = @import("terminalRenderer.zig");
const TerminalEditorInput = @import("terminalEditorInput.zig").TerminalEditorInput;
const TerminalContextKeysHandler = @import("terminalContextKeys.zig").TerminalContextKeysHandler;
const terminal_suggest = @import("../../terminalContrib/suggest/browser/terminal.suggest.contribution.zig");

pub const TERMINAL_CONTAINER_ID = "terminal";
pub const defaults_json = terminal_configuration.defaults_json;

pub const Host = struct {
    context: *anyopaque,
    allocator: Allocator,
    io: Io,
    window_events: *Queue,
    configuration: *?*ConfigurationService,
    panel_part: *PanelPart,
    lists: *list_service.ListService,
    pointer: *ui.Pointer,
    suppress_global_command: *bool,
    configuration_api: *const fn (*anyopaque) configuration_common.IConfigurationService,
    part: *const fn (*anyopaque) *EditorPart,
    groups_service: *const fn (*anyopaque) *editor_groups.EditorGroupsService,
    layout: *const fn (*anyopaque) *Layout,
    layout_api: *const fn (*anyopaque) layout_service_mod.IWorkbenchLayoutService,
    dialogs: *const fn (*anyopaque) dialogs_mod.IDialogService,
    context_menu: *const fn (*anyopaque) context_menus.IContextMenuService,
    panel_rect: *const fn (*anyopaque) ui.Rect,
    panel_shown: *const fn (*anyopaque) bool,
    active_panel_id: *const fn (*anyopaque) []const u8,
    panel_focused: *const fn (*anyopaque) bool,
    editor_focused: *const fn (*anyopaque) bool,
    overlay_blocks_input: *const fn (*anyopaque) bool,
    quick_input: *const fn (*anyopaque) *QuickInputService,
    close_editor_host: *const fn (*anyopaque) CloseEditorHost,
    close_tab: *const fn (*anyopaque, *GroupPane, *Tab) anyerror!void,
    open_panel: *const fn (*anyopaque, []const u8, bool) anyerror!bool,
    hide_panel: *const fn (*anyopaque) void,
    focus_panel: *const fn (*anyopaque) void,
    focus_editor: *const fn (*anyopaque) void,
    layout_all: *const fn (*anyopaque) void,
    sync_panel_visibility: *const fn (*anyopaque) anyerror!void,
    request_frame: *const fn (*anyopaque) void,
    update_part_focus: *const fn (*anyopaque) anyerror!void,
    workspace_folder_path: *const fn (*anyopaque) ?[]const u8,
    workspace_multi_root: *const fn (*anyopaque) bool,
    theme_palette: *const fn (*anyopaque) ?*const ThemeColors,
    ensure_global_service: *const fn (*anyopaque) anyerror!void,
    handle_global_key: *const fn (*anyopaque, *const ui.KeyEvent) anyerror!bool,
};

pub const Controller = struct {
    host: Host,
    service: ?*TerminalService = null,
    pty_host: ?*PtyHostService = null,
    pty_host_enabled: bool = false,
    input_encoder: terminal_input_mod.Encoder = .{},
    tabbed_view: terminal_panel.TerminalTabbedView = .{},
    action_services: terminal_actions.TerminalActionServices = undefined,
    context_keys: TerminalContextKeysHandler = undefined,
    context_keys_initialized: bool = false,
    suggest: terminal_suggest.Registration = undefined,
    focus_subscription: ?SignalSubscription = null,
    output_subscription: ?SignalSubscription = null,
    readiness_loop: ?*ui.HostLoop = null,
    ui_window: ?*ui.Window = null,
    cursor_provider: ?ui.Window.CursorRegistration = null,

    pub fn initInPlace(self: *Controller, host: Host, pty_host_enabled: bool) void {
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
    }

    pub fn initServices(self: *Controller) void {
        self.action_services = self.buildActionServices();
        self.tabbed_view.host = self.mouseHost();
    }

    pub fn attachList(self: *Controller) !void {
        try self.tabbed_view.attachList(self.host.lists);
    }

    pub fn attachQuickAccess(self: *Controller, quick_access: *QuickAccessService, commands: *CommandRegistry, instantiation: *InstantiationService) !void {
        self.suggest.quick_access = quick_access;
        try self.suggest.registerCommand(commands, instantiation);
    }

    pub fn initContextKeys(self: *Controller, keys: context_key_mod.IContextKeyService) !void {
        try self.context_keys.init(
            keys,
            self.host.part(self.host.context),
            self.host.panel_part,
            self.host.layout_api(self.host.context),
        );
        self.context_keys_initialized = true;
        errdefer {
            self.context_keys.deinit();
            self.context_keys_initialized = false;
        }
        if (self.service) |service| try self.context_keys.attach(service);
    }

    pub fn disposeListeners(self: *Controller) void {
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

    pub fn attachWindow(self: *Controller, window: ?*ui.Window) void {
        if (self.ui_window == window) return;
        if (self.cursor_provider) |reg| {
            self.cursor_provider = null;
            if (self.ui_window) |prev| prev.removeCursorProvider(reg);
        }
        self.ui_window = window;
        if (window) |win| {
            self.cursor_provider = win.addCursorProvider(.{
                .context = self,
                .resolve = resolveCursor,
                .priority = -100,
            }) catch null;
        }
    }

    fn resolveCursor(context: *anyopaque) ui.Window.CursorResult {
        const self: *Controller = @ptrCast(@alignCast(context));
        if (!self.host.panel_focused(self.host.context)) return .pass;
        const cursor = self.cursorCell() orelse return .suppress;
        return .{ .caret = .{ .row = cursor.row, .col = cursor.col, .shape = .block } };
    }

    pub fn deinit(self: *Controller) void {
        self.attachWindow(null);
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

    pub fn attachReadiness(self: *Controller, loop: *ui.HostLoop) !void {
        if (comptime builtin.os.tag == .windows) return;
        self.readiness_loop = loop;
        if (self.service) |service| try service.attachReadiness(loop);
    }

    pub fn detachReadiness(self: *Controller) void {
        if (self.service) |service| service.detachReadiness();
        self.readiness_loop = null;
    }

    pub fn detachReadinessIf(self: *Controller, loop: *ui.HostLoop) void {
        if (self.readiness_loop == loop) self.detachReadiness();
    }

    pub fn clearConfiguration(self: *Controller) void {
        if (self.service) |service| service.options.configuration = null;
    }

    pub fn setConfiguration(self: *Controller, config: ?*ConfigurationService) void {
        if (self.service) |service| service.options.configuration = config;
    }

    pub fn clearWorkspace(self: *Controller) void {
        if (self.service) |service| service.options.workspace_root = null;
    }

    pub fn syncWorkspace(self: *Controller) void {
        if (self.service) |service| {
            service.options.workspace_root = self.host.workspace_folder_path(self.host.context);
            service.options.multi_root = self.host.workspace_multi_root(self.host.context);
        }
    }

    pub fn syncFocusedInstance(self: *Controller, blocked: bool) void {
        if (self.service) |service| {
            if (service.setFocusedInstance(if (blocked) null else self.focusedTerminal())) {
                self.input_encoder.button_down = null;
            }
        }
    }

    pub fn skipsShell(self: *Controller, command_id: []const u8) bool {
        return terminal_common.skipsShell(command_id) or self.suggest.skipsShell(command_id, self.host.configuration.*);
    }

    pub fn terminalVisible(self: *const Controller) bool {
        if (!self.panelActive()) return false;
        return self.service != null and self.service.?.count() > 0;
    }

    pub fn panelActive(self: *const Controller) bool {
        return self.host.panel_shown(self.host.context) and
            std.mem.eql(u8, self.host.active_panel_id(self.host.context), TERMINAL_CONTAINER_ID);
    }

    pub fn terminalFocused(self: *const Controller) bool {
        return self.focusedTerminal() != null;
    }

    pub fn focusedTerminal(self: *const Controller) ?*TerminalInstance {
        if (self.host.panel_focused(self.host.context) and self.terminalVisible()) {
            return self.tabbed_view.focusedInstance(self.service.?);
        }
        if (!self.host.editor_focused(self.host.context)) return null;
        const pane = self.host.part(self.host.context).viewForGroup(self.host.groups_service(self.host.context).activeGroup()) orelse return null;
        const tab = pane.activeTab() orelse return null;
        return TerminalEditorInput.instanceOf(tab.input);
    }

    pub fn count(self: *const Controller) usize {
        const service = self.service orelse return 0;
        return service.instanceCount();
    }

    pub fn ensureService(self: *Controller) !*TerminalService {
        if (self.service) |service| return service;
        if (self.pty_host == null and self.pty_host_enabled) {
            self.pty_host = try PtyHostService.initLazy(self.host.allocator, self.host.io);
        }
        const service = try TerminalService.init(self.host.allocator, self.host.io, .{
            .workspace_root = self.host.workspace_folder_path(self.host.context),
            .window = self.host.window_events,
            .exit_handler = .{ .context = self, .callback = onNativeTerminalExit },
            .configuration = self.host.configuration.*,
            .multi_root = self.host.workspace_multi_root(self.host.context),
            .pty_host = self.pty_host,
        });
        try self.attachService(service);
        if (self.readiness_loop) |loop| try service.attachReadiness(loop);
        return service;
    }

    pub fn attachService(self: *Controller, service: *TerminalService) !void {
        errdefer service.deinit();
        try self.suggest.register(self.host.allocator, &service.contributions);
        service.options.configuration_api = self.host.configuration_api(self.host.context);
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
        self.service = service;
    }

    pub fn showTerminal(self: *Controller) !void {
        const service = try self.ensureService();
        if (service.count() == 0) _ = try service.create();
        self.tabbed_view.setListFocused(false);
        _ = try self.host.open_panel(self.host.context, TERMINAL_CONTAINER_ID, true);
        self.revealActiveTab();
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
        const pane = self.host.part(self.host.context).activeView() orelse return error.GroupPaneMissing;
        const service = try self.ensureService();
        _ = try service.createEditorWithProfile(pane, profile, true);
        self.revealEditor();
    }

    pub fn createInEditor(self: *Controller, pane: *GroupPane, parent: ?*TerminalInstance) !*Tab {
        const service = try self.ensureService();
        const tab = try service.createEditor(pane, parent);
        self.revealEditor();
        return tab;
    }

    pub fn openEditorToSide(self: *Controller, parent: ?*TerminalInstance) !void {
        try self.action_services.openEditorToSide(parent);
    }

    pub fn revealEditorMoved(self: *Controller, moved: bool) !void {
        if (moved) {
            if (self.service.?.count() == 0 and self.panelActive()) self.host.hide_panel(self.host.context);
            try self.host.sync_panel_visibility(self.host.context);
        }
        self.revealEditor();
    }

    pub fn moveToPanel(self: *Controller, pane: *GroupPane, tab: *Tab) !void {
        if (tab.terminal_control == null) return;
        const service = self.service orelse return;
        try service.moveToTerminalView(pane, tab, self.host.close_editor_host(self.host.context));
        try self.showTerminal();
    }

    pub fn showExtensionTerminal(self: *Controller, id: usize, preserve_focus: bool) !void {
        const service = self.service orelse return;
        if (try service.showInstance(id)) {
            self.tabbed_view.setListFocused(false);
            _ = try self.host.open_panel(self.host.context, TERMINAL_CONTAINER_ID, !preserve_focus);
            self.revealActiveTab();
            return;
        }
        for (self.host.part(self.host.context).group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                try pane.activateTab(tab);
                pane.group.service.activateGroup(pane.group);
                self.host.layout_all(self.host.context);
                if (!preserve_focus) self.host.focus_editor(self.host.context);
                return;
            }
        }
    }

    pub fn hideExtensionTerminal(self: *Controller, id: usize) void {
        const service = self.service orelse return;
        if (service.active()) |instance| {
            if (instance.id == id and self.panelActive()) self.host.hide_panel(self.host.context);
        }
    }

    pub fn disposeExtensionTerminal(self: *Controller, id: usize) !void {
        const service = self.service orelse return;
        if (service.disposePanelInstance(id, .extension)) return self.onPanelTerminalsRemoved(service);
        for (self.host.part(self.host.context).group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                const instance = TerminalEditorInput.instanceOf(tab.input) orelse continue;
                if (instance.id != id) continue;
                instance.exit_reason = .extension;
                return self.host.close_tab(self.host.context, pane, tab);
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
            if (self.panelActive() and self.terminalConfig().hide_on_last_closed) self.host.hide_panel(self.host.context);
            try self.host.sync_panel_visibility(self.host.context);
        }
        self.host.layout_all(self.host.context);
        self.revealActiveTab();
    }

    pub fn showRename(self: *Controller, instance: *TerminalInstance) !void {
        const service = self.service orelse return;
        try terminal_actions.showRenamePicker(service, self.host.quick_input(self.host.context), instance);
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
        for (self.host.part(self.host.context).group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (TerminalEditorInput.instanceOf(tab.input) == instance) {
                    return self.host.close_tab(self.host.context, pane, tab);
                }
            }
        }
    }

    const composite = @import("../../../browser/parts/paneCompositePart.zig");

    pub fn compositeBody(self: *Controller) composite.CompositeBody {
        return .{ .context = self, .unmount = unmountBody, .layout = layoutBody, .toolbar_width = toolbarWidth };
    }

    fn unmountBody(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.tabbed_view.unmount();
    }

    fn toolbarWidth(context: *anyopaque, rect: ui.Rect) usize {
        const self: *Controller = @ptrCast(@alignCast(context));
        return self.tabbed_view.toolbarWidth(rect, self.service orelse return 0);
    }

    fn layoutBody(context: *anyopaque, parent: *ui.Node, options: composite.CompositeLayout) !bool {
        const self: *Controller = @ptrCast(@alignCast(context));
        const service = self.service orelse return false;
        const title = options.title orelse return false;
        try self.tabbed_view.render(parent, service, title.rect, title.end, title.actions_start, options.palette);
        return true;
    }

    pub fn syncSize(self: *Controller) void {
        if (!self.terminalVisible()) return self.tabbed_view.cancelDrag();
        const service = self.service orelse return;
        const rect = self.host.panel_rect(self.host.context);
        self.tabbed_view.layoutInstances(rect, service);

        const parent = self.host.panel_part.pane.activeContainer() orelse return;
        self.tabbed_view.layoutDom(
            parent,
            service,
            rect,
            panel_part_mod.titleContentEnd(self.host.panel_part, rect),
            panel_part_mod.titleActionsStart(self.host.panel_part, rect),
            self.host.theme_palette(self.host.context),
            false,
        ) catch return;
        self.host.layout(self.host.context).layoutSashes(self.tabbed_view.toolbarWidth(rect, service)) catch {};
    }

    pub fn cursorCell(self: *const Controller) ?terminal_renderer.Cursor {
        if (!self.terminalVisible()) return null;
        const service = self.service orelse return null;
        const instance = service.active() orelse return null;
        if (self.tabbed_view.tab_list.focused) return null;
        const content = self.tabbed_view.layoutForService(self.host.panel_rect(self.host.context), service).terminal;
        return terminal_renderer.cursorCell(&instance.emulator, service.group.paneRect(content, service.group.active));
    }

    pub fn handleKey(self: *Controller, event: *const ui.KeyEvent) !bool {
        if (self.host.overlay_blocks_input(self.host.context)) return false;
        const in_panel = self.host.panel_focused(self.host.context) and self.panelActive();
        if (in_panel and self.tabbed_view.tab_list.focused) return self.tabbed_view.dispatchKey(event);
        const instance = self.focusedTerminal() orelse return in_panel;
        if (in_panel) {
            try self.host.ensure_global_service(self.host.context);
            self.host.suppress_global_command.* = false;
            const handled = self.tabbed_view.dispatchKey(event);
            if (handled and !self.host.suppress_global_command.*) return true;
            self.host.suppress_global_command.* = false;
        } else if (try self.host.handle_global_key(self.host.context, event)) return true;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.host.allocator);
        self.input_encoder.key(self.host.allocator, &instance.emulator, event.*, &out) catch return true;
        if (out.items.len > 0) {
            instance.writeInput(out.items);
            instance.scrollToBottom();
        }
        return true;
    }

    pub fn handleMouse(self: *Controller, ui_window: *ui.Window, event: *const ui.MouseEvent) bool {
        if (self.service == null) return false;
        const left_press = event.kind == .down and event.button == .left;
        if (self.panelActive()) {
            if (self.tabbed_view.dispatchMouse(ui_window, event)) |handled| return handled;
        }
        const pane = self.host.part(self.host.context).viewAt(event.x, event.y) orelse return false;
        const tab = pane.activeTab() orelse return false;
        const instance = TerminalEditorInput.instanceOf(tab.input) orelse return false;
        const chrome: f64 = @floatFromInt(pane.chromeHeight());
        const rect: ui.Rect = ui.Rect.fromFloats(pane.rect.floatX(), pane.rect.floatY() + chrome, pane.rect.floatW(), @max(0, pane.rect.floatH() - chrome));
        if (!terminal_panel.contains(rect, event.x, event.y)) return false;
        if (left_press) {
            self.host.groups_service(self.host.context).activateGroup(pane.group);
            self.host.focus_editor(self.host.context);
        }
        return self.routeMouse(instance, rect, event);
    }

    pub fn paste(self: *Controller, content: []const u8) !void {
        const instance = self.focusedTerminal() orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.host.allocator);
        try self.input_encoder.paste(&instance.emulator, self.host.allocator, content, &out);
        if (out.items.len == 0) return;
        instance.writeInput(out.items);
        instance.scrollToBottom();
    }

    pub fn mouseHost(self: *Controller) terminal_panel.TerminalTabbedView.MouseHost {
        return .{
            .context = self,
            .pointer = self.host.pointer,
            .actions = &self.action_services,
            .menus = self.host.context_menu(self.host.context),
            .sync_size = struct {
                fn resize(ctx: *anyopaque) void {
                    const controller: *Controller = @ptrCast(@alignCast(ctx));
                    controller.syncSize();
                }
            }.resize,
            .report_mouse = struct {
                fn send(ctx: *anyopaque, index: usize, rect: ui.Rect, event: *const ui.MouseEvent) bool {
                    const controller: *Controller = @ptrCast(@alignCast(ctx));
                    const service = controller.service orelse return false;
                    return controller.routeMouse(service.at(index) orelse return false, rect, event);
                }
            }.send,
        };
    }

    fn routeMouse(self: *Controller, instance: *TerminalInstance, content: ui.Rect, event: *const ui.MouseEvent) bool {
        self.host.pointer.* = .text;
        var local = event.*;
        local.x -= content.x.snap();
        local.y -= content.y.snap();
        if ((event.kind == .wheel or event.kind == .down or event.kind == .up or event.kind == .move) and
            !instance.emulator.mouseReporting())
        {
            if (event.kind == .wheel) {
                instance.scroll(event.delta_y);
            }
            return true;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.host.allocator);
        const written = self.input_encoder.mouse(
            self.host.allocator,
            &instance.emulator,
            local,
            instance.cols,
            instance.rows,
            &out,
        ) catch false;
        if (written) instance.writeInput(out.items);
        return true;
    }

    fn buildActionServices(self: *Controller) terminal_actions.TerminalActionServices {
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
                c.host.hide_panel(c.host.context);
            }
            fn panelActiveFn(context: *anyopaque) bool {
                return get(context).panelActive();
            }
            fn panelRectFn(context: *anyopaque) ui.Rect {
                const c = get(context);
                return c.host.panel_rect(c.host.context);
            }
            fn panelFocusedFn(context: *anyopaque) bool {
                const c = get(context);
                return c.host.panel_focused(c.host.context);
            }
            fn editorFocusedFn(context: *anyopaque) bool {
                const c = get(context);
                return c.host.editor_focused(c.host.context);
            }
            fn focusedTerminalFn(context: *anyopaque) ?*TerminalInstance {
                return get(context).focusedTerminal();
            }
            fn focusPanelFn(context: *anyopaque) void {
                const c = get(context);
                c.host.focus_panel(c.host.context);
            }
            fn layoutFn(context: *anyopaque) void {
                const c = get(context);
                c.host.layout_all(c.host.context);
            }
            fn panelInstancesRemoved(context: *anyopaque, service: *TerminalService) !void {
                try get(context).onPanelTerminalsRemoved(service);
            }
        };
        return .{
            .context = self,
            .slot = &self.service,
            .configuration = self.host.configuration,
            .configuration_api = self.host.configuration_api(self.host.context),
            .part = self.host.part(self.host.context),
            .tabbed_view = &self.tabbed_view,
            .input = self.host.quick_input(self.host.context),
            .dialogs = self.host.dialogs(self.host.context),
            .close_host = self.host.close_editor_host(self.host.context),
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
            .layout = Adapter.layoutFn,
            .layout_service = self.host.layout_api(self.host.context),
            .panel_instances_removed = Adapter.panelInstancesRemoved,
        };
    }

    fn revealEditor(self: *Controller) void {
        self.host.layout_all(self.host.context);
        self.host.focus_editor(self.host.context);
    }

    fn revealActiveTab(self: *Controller) void {
        const service = self.service orelse return;
        self.tabbed_view.revealActive(service, self.host.panel_rect(self.host.context));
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
        self.host.request_frame(self.host.context);
    }

    fn onListFocus(context: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(context));
        self.host.update_part_focus(self.host.context) catch {};
    }

    fn onActiveInstanceChanged(self: *Controller) !void {
        try self.host.update_part_focus(self.host.context);
    }

    fn onOutputChanged(self: *Controller) !void {
        self.host.request_frame(self.host.context);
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
