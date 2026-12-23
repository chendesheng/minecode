// Port of the Output panel registration, ViewTitle actions and dynamic
// channel switch menu in
// `src/vs/workbench/contrib/output/browser/output.contribution.ts`.
//
// `Controller` binds the active/output-filter context keys and keeps the
// per-channel switch-output actions synchronized with channel registration.
// Remaining gaps: compound log channels, Export Logs..., Import Log...,
// Open Output in New Window, default log-level persistence and category
// filters are not ported. Save Output As... uses Quick Input for the path.
const std = @import("std");
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const output = @import("../../../services/output/common/output.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const views_service = @import("../../../services/views/common/viewsService.zig");
const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const QuickPickItem = quick_input.QuickPickItem;
const OutputView = @import("outputView.zig").OutputViewPane;
const OutputService = @import("outputServices.zig").OutputService;
const std_uri = @import("../../../../base/common/stdUri.zig");
const opener_mod = @import("../../../../platform/opener/common/opener.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const log_mod = @import("../../../../platform/log/common/log.zig");
const view_filter_mod = @import("../../../browser/parts/views/viewFilter.zig");
const CommandRegistry = @import("../../../browser/commands.zig").CommandRegistry;
const InstantiationService = @import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;

const switch_output_menu = actions.MenuId{ .id = "workbench.output.menu.switchOutput" };
const log_level_menu = actions.MenuId{ .id = "workbench.output.menu.logLevel" };

const output_view_when: contextkey.Expr = .{ .Equals = .{ .key = "view", .value = .{ .string = output.OUTPUT_VIEW_ID } } };
const active_log_output: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_LOG_FILE_OUTPUT, .value = .{ .boolean = true } } };
const output_log_when: contextkey.Expr = .{ .And = @constCast(&[_]*const contextkey.Expr{ &output_view_when, &active_log_output }) };
const active_log_level_settable: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_OUTPUT_LEVEL_SETTABLE, .value = .{ .boolean = true } } };
const output_level_settable_when: contextkey.Expr = .{ .And = @constCast(&[_]*const contextkey.Expr{ &output_view_when, &active_log_level_settable }) };
const output_filter_focused: contextkey.Expr = .{ .Equals = .{ .key = output.OUTPUT_FILTER_FOCUS_CONTEXT, .value = .{ .boolean = true } } };
const output_scroll_locked: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_OUTPUT_SCROLL_LOCK, .value = .{ .boolean = true } } };
const show_trace: contextkey.Expr = .{ .Equals = .{ .key = output.SHOW_TRACE_FILTER_CONTEXT, .value = .{ .boolean = true } } };
const show_debug: contextkey.Expr = .{ .Equals = .{ .key = output.SHOW_DEBUG_FILTER_CONTEXT, .value = .{ .boolean = true } } };
const show_info: contextkey.Expr = .{ .Equals = .{ .key = output.SHOW_INFO_FILTER_CONTEXT, .value = .{ .boolean = true } } };
const show_warning: contextkey.Expr = .{ .Equals = .{ .key = output.SHOW_WARNING_FILTER_CONTEXT, .value = .{ .boolean = true } } };
const show_error: contextkey.Expr = .{ .Equals = .{ .key = output.SHOW_ERROR_FILTER_CONTEXT, .value = .{ .boolean = true } } };
const active_level_trace: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_OUTPUT_LEVEL, .value = .{ .string = "trace" } } };
const active_level_debug: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_OUTPUT_LEVEL, .value = .{ .string = "debug" } } };
const active_level_info: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_OUTPUT_LEVEL, .value = .{ .string = "info" } } };
const active_level_warning: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_OUTPUT_LEVEL, .value = .{ .string = "warn" } } };
const active_level_error: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_OUTPUT_LEVEL, .value = .{ .string = "error" } } };
const active_level_off: contextkey.Expr = .{ .Equals = .{ .key = output.CONTEXT_ACTIVE_OUTPUT_LEVEL, .value = .{ .string = "off" } } };

pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "output.smartScroll.enabled",
        .value_type = "boolean",
        .description = "Enable/disable the ability of smart scrolling in the output view. Smart scrolling allows you to lock scrolling automatically when you click in the output view or scroll up and unlocks when you click in the last line or scroll to the bottom.",
        .default = .{ .bool = true },
        .scope = .WINDOW,
    },
};

pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try registry.registerViews(&.{.{ .id = output.OUTPUT_VIEW_ID, .name = "Output" }}, output.OUTPUT_VIEW_ID);
}

pub fn registerViewContainer(registry: *views.ViewContainersRegistry) !void {
    _ = try registry.register(.{ .id = output.OUTPUT_VIEW_ID, .title = "Output", .icon = terminal_icon.codicon(codicons.Codicon.output, "≡"), .hide_if_empty = true, .order = 1, .storage_id = output.OUTPUT_VIEW_ID }, .panel, .{ .do_not_register_open_command = true });
}

pub const view_actions = [_]actions.Action2{
    .{ .command = .{ .id = "workbench.action.output.toggleOutput", .title = "Toggle Output", .category = "View" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggle },
    .{ .command = .{ .id = "workbench.output.action.clearOutput", .title = "Clear Output", .category = "View", .icon = codicons.Codicon.clearAll.id }, .f1 = true, .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .when = &output_view_when, .group = "navigation", .order = 2 }}, .context = @constCast(&{}), .run_fn = clear },
    .{ .command = .{ .id = "workbench.action.output.showOutputChannels", .title = "Show Output Channels...", .category = "Output" }, .f1 = true, .context = @constCast(&{}), .run_fn = showChannels },
    .{ .command = .{ .id = "workbench.output.action.toggleAutoScroll", .title = "Toggle Auto Scrolling", .tooltip = "Turn Auto Scrolling Off", .icon = codicons.Codicon.lock.id, .toggled = &output_scroll_locked, .toggle_info = .{ .condition = &output_scroll_locked, .icon = codicons.Codicon.unlock.id, .tooltip = "Turn Auto Scrolling On" } }, .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .when = &output_view_when, .group = "navigation", .order = 3 }}, .context = @constCast(&{}), .run_fn = toggleAutoScroll },
    .{ .command = .{ .id = "workbench.action.saveActiveLogOutputAs", .title = "Save Output As..." }, .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .when = &output_view_when, .group = "1_export", .order = 1 }}, .context = @constCast(&{}), .run_fn = saveActiveLogAs },
    .{ .command = .{ .id = "workbench.action.openActiveLogOutputFile", .title = "Open Output in Editor", .icon = codicons.Codicon.goToFile.id }, .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .when = &output_view_when, .group = "navigation", .order = 4, .is_hidden_by_default = true }}, .context = @constCast(&{}), .run_fn = openActiveLogFile },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.clearFilterText", .title = "Clear filters text" }, .keybindings = &.{.{
        .id = "workbench.actions.workbench.panel.output.clearFilterText",
        .weight = 200,
        .when = &output_filter_focused,
        .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) },
    }}, .context = @constCast(&{}), .run_fn = clearFilterText },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.trace", .title = "Trace", .toggled = &show_trace }, .menus = &.{.{ .id = view_filter_mod.view_filter_submenu, .when = &output_log_when, .group = "2_log_filter", .order = 0 }}, .context = @constCast(&{}), .run_fn = toggleTrace },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.debug", .title = "Debug", .toggled = &show_debug }, .menus = &.{.{ .id = view_filter_mod.view_filter_submenu, .when = &output_log_when, .group = "2_log_filter", .order = 1 }}, .context = @constCast(&{}), .run_fn = toggleDebug },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.info", .title = "Info", .toggled = &show_info }, .menus = &.{.{ .id = view_filter_mod.view_filter_submenu, .when = &output_log_when, .group = "2_log_filter", .order = 2 }}, .context = @constCast(&{}), .run_fn = toggleInfo },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.warning", .title = "Warning", .toggled = &show_warning }, .menus = &.{.{ .id = view_filter_mod.view_filter_submenu, .when = &output_log_when, .group = "2_log_filter", .order = 3 }}, .context = @constCast(&{}), .run_fn = toggleWarning },
    .{ .command = .{ .id = "workbench.actions.workbench.panel.output.toggle.error", .title = "Error", .toggled = &show_error }, .menus = &.{.{ .id = view_filter_mod.view_filter_submenu, .when = &output_log_when, .group = "2_log_filter", .order = 4 }}, .context = @constCast(&{}), .run_fn = toggleError },
    .{ .command = .{ .id = "workbench.action.output.activeOutputLogLevel.1", .title = "Trace", .toggled = &active_level_trace }, .menus = &.{.{ .id = log_level_menu, .group = "0_level", .order = 0 }}, .context = @constCast(&{}), .run_fn = setTraceLogLevel },
    .{ .command = .{ .id = "workbench.action.output.activeOutputLogLevel.2", .title = "Debug", .toggled = &active_level_debug }, .menus = &.{.{ .id = log_level_menu, .group = "0_level", .order = 1 }}, .context = @constCast(&{}), .run_fn = setDebugLogLevel },
    .{ .command = .{ .id = "workbench.action.output.activeOutputLogLevel.3", .title = "Info", .toggled = &active_level_info }, .menus = &.{.{ .id = log_level_menu, .group = "0_level", .order = 2 }}, .context = @constCast(&{}), .run_fn = setInfoLogLevel },
    .{ .command = .{ .id = "workbench.action.output.activeOutputLogLevel.4", .title = "Warning", .toggled = &active_level_warning }, .menus = &.{.{ .id = log_level_menu, .group = "0_level", .order = 3 }}, .context = @constCast(&{}), .run_fn = setWarningLogLevel },
    .{ .command = .{ .id = "workbench.action.output.activeOutputLogLevel.5", .title = "Error", .toggled = &active_level_error }, .menus = &.{.{ .id = log_level_menu, .group = "0_level", .order = 4 }}, .context = @constCast(&{}), .run_fn = setErrorLogLevel },
    .{ .command = .{ .id = "workbench.action.output.activeOutputLogLevel.0", .title = "Off", .toggled = &active_level_off }, .menus = &.{.{ .id = log_level_menu, .group = "0_level", .order = 5 }}, .context = @constCast(&{}), .run_fn = setOffLogLevel },
};

fn toggleLevel(accessor: ServicesAccessor, level: output.OutputLogLevel) !void {
    const service = try accessor.get(output.output_service_id);
    service.setFilterLevel(level, !service.filterLevelEnabled(level));
}

const SaveState = struct {
    service: output.IOutputService,
    channel_id: []u8,

    fn deinit(self: *SaveState) void {
        const allocator = self.service.allocator;
        allocator.free(self.channel_id);
        allocator.destroy(self);
    }

    fn accepted(context: *anyopaque, value: ?[]const u8) !void {
        const self: *SaveState = @ptrCast(@alignCast(context));
        defer self.deinit();
        const path = value orelse return;
        if (path.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.service.allocator);
        defer arena.deinit();
        const encoded = try std_uri.encodedResource(arena.allocator(), .{ .scheme = "file", .path = .{ .raw = path } });
        const uri = std.Uri.parse(encoded) catch return;
        try self.service.saveOutputAs(uri, self.channel_id);
    }
};

fn saveActiveLogAs(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = (try accessor.get(output.output_service_id)).*;
    const channel = service.getActiveChannel() orelse return;
    const quick = (try accessor.get(quick_input.quick_input_service_id)).*;
    const state = try service.allocator.create(SaveState);
    errdefer service.allocator.destroy(state);
    state.* = .{ .service = service, .channel_id = try service.allocator.dupe(u8, channel.id) };
    errdefer service.allocator.free(state.channel_id);
    // The terminal uses Quick Input in place of the native save dialog.
    const default_path = try std.fmt.allocPrint(service.allocator, "{s}.log", .{channel.label});
    defer service.allocator.free(default_path);
    try quick.input(default_path, SaveState.accepted, state);
}

fn toggleAutoScroll(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    const view = api.getActiveViewWithId(OutputView) orelse return;
    view.toggleAutoScroll();
}

fn openActiveLogFile(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(output.output_service_id);
    const channel = service.getActiveChannel() orelse return;
    const source = channel.source orelse return;
    var arena = std.heap.ArenaAllocator.init(service.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opener = (try accessor.get(opener_mod.opener_service_id)).*;
    opener.open(.{
        .scheme = std_uri.scheme(source),
        .authority = std_uri.authority(source, a) catch "",
        .path = std_uri.path(source, a) catch "",
        .query = std_uri.query(source, a) catch "",
        .fragment = std_uri.fragment(source, a) catch "",
    }, null);
}

fn clearFilterText(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    if (api.getActiveViewWithId(OutputView)) |view| {
        try view.clearFilterText();
    } else {
        const service = try accessor.get(output.output_service_id);
        try service.setFilterText("");
    }
}

fn setLogLevel(accessor: ServicesAccessor, level: log_mod.LogLevel) void {
    const service = accessor.get(output.output_service_id) catch return;
    const channel = service.getActiveChannel() orelse return;
    const descriptor = service.getChannelDescriptor(channel.id) orelse return;
    service.setLogLevel(descriptor, level);
}

fn setTraceLogLevel(_: *anyopaque, accessor: ServicesAccessor) !void {
    setLogLevel(accessor, .trace);
}
fn setDebugLogLevel(_: *anyopaque, accessor: ServicesAccessor) !void {
    setLogLevel(accessor, .debug);
}
fn setInfoLogLevel(_: *anyopaque, accessor: ServicesAccessor) !void {
    setLogLevel(accessor, .info);
}
fn setWarningLogLevel(_: *anyopaque, accessor: ServicesAccessor) !void {
    setLogLevel(accessor, .warning);
}
fn setErrorLogLevel(_: *anyopaque, accessor: ServicesAccessor) !void {
    setLogLevel(accessor, .err);
}
fn setOffLogLevel(_: *anyopaque, accessor: ServicesAccessor) !void {
    setLogLevel(accessor, .off);
}

fn toggleTrace(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .trace);
}
fn toggleDebug(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .debug);
}
fn toggleInfo(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .info);
}
fn toggleWarning(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .warning);
}
fn toggleError(_: *anyopaque, accessor: ServicesAccessor) !void {
    return toggleLevel(accessor, .error_level);
}

fn toggle(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    if (api.isViewVisible(OutputView.ID)) try api.closeView(OutputView.ID) else _ = try api.openView(OutputView, true);
}

fn clear(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(output.output_service_id);
    if (service.getActiveChannel()) |channel| try channel.clear();
}

const SwitchState = struct {
    arena: std.heap.ArenaAllocator,
    service: output.IOutputService,
    preserve_focus: bool,

    fn deinit(self: *SwitchState) void {
        self.arena.deinit();
        self.service.allocator.destroy(self);
    }

    fn onPick(context: *anyopaque, item: ?*const quick_input.Item) anyerror!void {
        const self: *SwitchState = @ptrCast(@alignCast(context));
        defer self.deinit();
        const selected = item orelse return;
        _ = try self.service.showChannel(selected.id, self.preserve_focus);
    }
};

fn showChannels(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(output.output_service_id);
    const quick = try accessor.get(quick_input.quick_input_service_id);
    try pickChannel(service.*, quick.*, false);
}

/// Enter in the terminal view uses the same picker as Show Output Channels.
/// Copy descriptor data because extensions can unregister during a pick.
pub fn pickChannel(service: output.IOutputService, quick: quick_input.IQuickInputService, preserve_focus: bool) !void {
    const state = try service.allocator.create(SwitchState);
    state.* = .{ .arena = .init(service.allocator), .service = service, .preserve_focus = preserve_focus };
    errdefer state.deinit();
    const arena = state.arena.allocator();
    const channels = try service.getChannelDescriptors(arena);
    if (channels.len == 0) return state.deinit();
    var entries: std.ArrayList(QuickPickItem) = .empty;
    try entries.ensureTotalCapacity(arena, channels.len + 1);
    for ([_]bool{ true, false }) |extensions| {
        if (!extensions and entries.items.len != 0 and entries.items.len < channels.len)
            entries.appendAssumeCapacity(.{ .separator = .{} });
        for (channels) |channel| {
            if ((channel.extension_id != null) != extensions) continue;
            entries.appendAssumeCapacity(.{ .item = .{
                .id = try arena.dupe(u8, channel.id),
                .label = try arena.dupe(u8, channel.label),
            } });
        }
    }
    try quick.pick(entries.items, .{ .placeholder = "Select Output Channel" }, SwitchState.onPick, state);
}

const ChannelBinding = struct {
    channel_id: []u8,
    action_id: []u8,
    toggled: *contextkey.Expr,
};

/// Runtime counterpart of `OutputContribution` in `output.contribution.ts`:
/// binds the output context keys and keeps the per-channel switch-output menu
/// actions synchronized with the output service's channel registry.
pub const Controller = struct {
    initialized: bool = false,
    allocator: std.mem.Allocator = undefined,
    commands: ?*CommandRegistry = null,
    instantiation: ?*InstantiationService = null,
    service: ?*OutputService = null,
    keys: ?contextkey.IContextKeyService = null,
    switch_registration: ?actions.MenuRegistry.Registration = null,
    log_level_registration: ?actions.MenuRegistry.Registration = null,
    channels: std.StringHashMapUnmanaged(*ChannelBinding) = .empty,
    active_listener: ?usize = null,
    change_listener: ?usize = null,
    register_listener: ?usize = null,
    remove_listener: ?usize = null,
    loggers_listener: ?usize = null,
    active_channel_key: ?contextkey.IContextKey = null,
    active_file_output_key: ?contextkey.IContextKey = null,
    active_log_output_key: ?contextkey.IContextKey = null,
    level_settable_key: ?contextkey.IContextKey = null,
    active_level_key: ?contextkey.IContextKey = null,
    level_default_key: ?contextkey.IContextKey = null,
    show_trace_key: ?contextkey.IContextKey = null,
    show_debug_key: ?contextkey.IContextKey = null,
    show_info_key: ?contextkey.IContextKey = null,
    show_warning_key: ?contextkey.IContextKey = null,
    show_error_key: ?contextkey.IContextKey = null,

    pub fn attach(
        self: *Controller,
        commands: *CommandRegistry,
        instantiation: *InstantiationService,
        service: *OutputService,
        keys: contextkey.IContextKeyService,
    ) !void {
        if (self.initialized) return;
        self.allocator = commands.allocator;
        self.commands = commands;
        self.instantiation = instantiation;
        self.service = service;
        self.keys = keys;
        self.initialized = true;
        errdefer self.deinit();

        self.active_channel_key = try keys.createKey(output.ACTIVE_OUTPUT_CHANNEL_CONTEXT, .{ .string = "" });
        self.active_file_output_key = try keys.createKey(output.CONTEXT_ACTIVE_FILE_OUTPUT, .{ .boolean = false });
        self.active_log_output_key = try keys.createKey(output.CONTEXT_ACTIVE_LOG_FILE_OUTPUT, .{ .boolean = false });
        self.level_settable_key = try keys.createKey(output.CONTEXT_ACTIVE_OUTPUT_LEVEL_SETTABLE, .{ .boolean = false });
        self.active_level_key = try keys.createKey(output.CONTEXT_ACTIVE_OUTPUT_LEVEL, .{ .string = "" });
        self.level_default_key = try keys.createKey(output.CONTEXT_ACTIVE_OUTPUT_LEVEL_IS_DEFAULT, .{ .boolean = false });
        self.show_trace_key = try keys.createKey(output.SHOW_TRACE_FILTER_CONTEXT, .{ .boolean = service.filter_trace });
        self.show_debug_key = try keys.createKey(output.SHOW_DEBUG_FILTER_CONTEXT, .{ .boolean = service.filter_debug });
        self.show_info_key = try keys.createKey(output.SHOW_INFO_FILTER_CONTEXT, .{ .boolean = service.filter_info });
        self.show_warning_key = try keys.createKey(output.SHOW_WARNING_FILTER_CONTEXT, .{ .boolean = service.filter_warning });
        self.show_error_key = try keys.createKey(output.SHOW_ERROR_FILTER_CONTEXT, .{ .boolean = service.filter_error });

        self.switch_registration = try commands.menus.appendSubmenuItemTracked(actions.menu_ids.ViewTitle, .{
            .submenu = switch_output_menu,
            .title = "Switch Output",
            .group = "navigation",
            .when = &output_view_when,
            .order = 1,
            .is_selection = true,
        });
        self.log_level_registration = try commands.menus.appendSubmenuItemTracked(actions.menu_ids.ViewTitle, .{
            .submenu = log_level_menu,
            .title = "Set Log Level...",
            .group = "navigation",
            .when = &output_level_settable_when,
            .order = 6,
            .icon = codicons.Codicon.gear.id,
        });

        const descriptors = try service.getChannelDescriptors(self.allocator);
        defer self.allocator.free(descriptors);
        for (descriptors) |descriptor| try self.registerChannelAction(descriptor);

        self.active_listener = try service.on_active_output_channel.listen(self, onActiveChanged);
        self.change_listener = try service.on_did_change.listen(self, onDidChange);
        self.register_listener = try service.on_did_register_channel.listen(self, onChannelRegistered);
        self.remove_listener = try service.on_did_remove_channel.listen(self, onChannelRemoved);
        self.loggers_listener = try service.loggers.on_did_change_loggers.listen(self, onLoggersChanged);
        self.syncActive();
        self.syncFilterContexts();
    }

    pub fn deinit(self: *Controller) void {
        if (!self.initialized) return;
        if (self.service) |service| {
            if (self.active_listener) |id| service.on_active_output_channel.unlisten(id);
            if (self.change_listener) |id| service.on_did_change.unlisten(id);
            if (self.register_listener) |id| service.on_did_register_channel.unlisten(id);
            if (self.remove_listener) |id| service.on_did_remove_channel.unlisten(id);
            if (self.loggers_listener) |id| service.loggers.on_did_change_loggers.unlisten(id);
        }
        self.active_listener = null;
        self.change_listener = null;
        self.register_listener = null;
        self.remove_listener = null;
        self.loggers_listener = null;
        if (self.switch_registration) |*registration| registration.dispose();
        self.switch_registration = null;
        if (self.log_level_registration) |*registration| registration.dispose();
        self.log_level_registration = null;
        var iterator = self.channels.valueIterator();
        while (iterator.next()) |binding| {
            if (self.commands) |commands| commands.unregister(binding.*.action_id);
            self.freeBinding(binding.*);
        }
        self.channels.deinit(self.allocator);
        self.channels = .empty;
        disposeControllerKey(&self.active_channel_key);
        disposeControllerKey(&self.active_file_output_key);
        disposeControllerKey(&self.active_log_output_key);
        disposeControllerKey(&self.level_settable_key);
        disposeControllerKey(&self.active_level_key);
        disposeControllerKey(&self.level_default_key);
        disposeControllerKey(&self.show_trace_key);
        disposeControllerKey(&self.show_debug_key);
        disposeControllerKey(&self.show_info_key);
        disposeControllerKey(&self.show_warning_key);
        disposeControllerKey(&self.show_error_key);
        self.commands = null;
        self.instantiation = null;
        self.service = null;
        self.keys = null;
        self.initialized = false;
    }

    fn disposeControllerKey(field: *?contextkey.IContextKey) void {
        if (field.*) |key| {
            key.dispose();
            field.* = null;
        }
    }

    fn registerChannelAction(self: *Controller, descriptor: output.IOutputChannelDescriptor) !void {
        if (self.channels.contains(descriptor.id)) return;
        try self.channels.ensureUnusedCapacity(self.allocator, 1);
        const binding = try self.allocator.create(ChannelBinding);
        errdefer self.allocator.destroy(binding);
        const channel_id = try self.allocator.dupe(u8, descriptor.id);
        errdefer self.allocator.free(channel_id);
        const action_id = try std.fmt.allocPrint(self.allocator, "workbench.action.output.show.{s}", .{descriptor.id});
        errdefer self.allocator.free(action_id);
        const toggled = try self.allocator.create(contextkey.Expr);
        errdefer self.allocator.destroy(toggled);
        toggled.* = .{ .Equals = .{ .key = output.ACTIVE_OUTPUT_CHANNEL_CONTEXT, .value = .{ .string = channel_id } } };
        binding.* = .{ .channel_id = channel_id, .action_id = action_id, .toggled = toggled };
        const commands = self.commands orelse return error.ControllerNotAttached;
        const instantiation = self.instantiation orelse return error.ControllerNotAttached;
        const group: []const u8 = if (descriptor.user)
            "2_user_outputchannels"
        else if (descriptor.extension_id != null)
            "0_ext_outputchannels"
        else
            "1_core_outputchannels";
        const action2: actions.Action2 = .{
            .command = .{ .id = action_id, .title = descriptor.label, .toggled = toggled },
            .menus = &.{.{ .id = switch_output_menu, .group = group }},
            .context = binding,
            .run_fn = runChannelAction,
        };
        try commands.registerAction(instantiation, action2);
        self.channels.putAssumeCapacityNoClobber(binding.channel_id, binding);
    }

    fn freeBinding(self: *Controller, binding: *ChannelBinding) void {
        self.allocator.free(binding.action_id);
        self.allocator.free(binding.channel_id);
        self.allocator.destroy(binding.toggled);
        self.allocator.destroy(binding);
    }

    fn runChannelAction(context: *anyopaque, accessor: ServicesAccessor) !void {
        const binding: *ChannelBinding = @ptrCast(@alignCast(context));
        const service = (try accessor.get(output.output_service_id)).*;
        _ = try service.showChannel(binding.channel_id, true);
    }

    fn syncActive(self: *Controller) void {
        const service = self.service orelse return;
        const active = service.active;
        if (self.active_channel_key) |key| key.set(.{ .string = if (active) |channel| channel.descriptor.id else "" });
        if (self.active_file_output_key) |key| key.set(.{ .boolean = if (active) |channel| channel.descriptor.source != null else false });
        if (self.active_log_output_key) |key| key.set(.{ .boolean = if (active) |channel| channel.descriptor.log else false });
        var settable = false;
        var level_text: []const u8 = "";
        if (active) |channel| {
            settable = service.canSetLogLevel(channel.descriptor);
            if (service.getLogLevel(channel.descriptor)) |level| level_text = log_mod.LogLevelToString(level);
        }
        if (self.level_settable_key) |key| key.set(.{ .boolean = settable });
        if (self.active_level_key) |key| key.set(.{ .string = level_text });
        if (self.level_default_key) |key| key.set(.{ .boolean = false });
    }

    fn syncFilterContexts(self: *Controller) void {
        const service = self.service orelse return;
        if (self.show_trace_key) |key| key.set(.{ .boolean = service.filter_trace });
        if (self.show_debug_key) |key| key.set(.{ .boolean = service.filter_debug });
        if (self.show_info_key) |key| key.set(.{ .boolean = service.filter_info });
        if (self.show_warning_key) |key| key.set(.{ .boolean = service.filter_warning });
        if (self.show_error_key) |key| key.set(.{ .boolean = service.filter_error });
    }

    fn onActiveChanged(_: void, self: *Controller) !void {
        self.syncActive();
    }

    fn onDidChange(_: void, self: *Controller) !void {
        self.syncFilterContexts();
    }

    fn onLoggersChanged(_: void, self: *Controller) !void {
        self.syncActive();
    }

    fn onChannelRegistered(id: []const u8, self: *Controller) !void {
        const service = self.service orelse return;
        const descriptor = service.getChannelDescriptor(id) orelse return;
        self.registerChannelAction(descriptor) catch |err| std.log.scoped(.output).warn("output channel action registration failed: {s}", .{@errorName(err)});
    }

    fn onChannelRemoved(id: []const u8, self: *Controller) !void {
        if (self.channels.fetchRemove(id)) |entry| {
            const binding = entry.value;
            if (self.commands) |commands| commands.unregister(binding.action_id);
            self.freeBinding(binding);
        }
    }
};
