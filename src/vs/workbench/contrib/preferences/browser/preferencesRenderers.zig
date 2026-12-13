// Port of src/vs/workbench/contrib/preferences/browser/preferencesRenderers.ts.
// The terminal uses a model decoration for the cursor edit cog and the window
// deadline queue for Delayer. Diagnostics go through MarkerService. The local
// workbench has no remote authority, switchable profiles or restricted mode.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const model_mod = @import("../../../../editor/common/model.zig");
const Range = @import("../../../../editor/common/core/range.zig").Range;
const SettingsEditorModel = @import("../../../services/preferences/common/preferencesModels.zig").SettingsEditorModel;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const registry = @import("../../../../platform/configuration/common/configurationRegistry.zig");
const markers = @import("../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const timers = @import("../../../../base/common/async.zig");
const Trust = @import("../../../services/workspaces/common/workspaceTrust.zig").WorkspaceTrustManagementService;
const preferences = @import("../common/preferences.zig");
const Setting = SettingsEditorModel.Setting;
const Data = markers.MarkerData;

pub const UserSettingsRenderer = struct {
    editor: *Editor,
    settings: *SettingsEditorModel,
    unsupported: UnsupportedSettingsRenderer,
    workspace: ?WorkspaceConfigurationRenderer = null,
    edit: EditSettingRenderer = .{},
    delayer: timers.RunOnceScheduler(*UserSettingsRenderer),
    content: ?Subscription = null,
    defaults: ?Subscription = null,
    cursor: ?Subscription = null,
    window: ?Subscription = null,

    pub fn init(editor: *Editor, settings: *SettingsEditorModel, config: configuration.IConfigurationService, trust: Trust) !*UserSettingsRenderer {
        const self = try editor.allocator.create(UserSettingsRenderer);
        errdefer editor.allocator.destroy(self);
        self.* = .{
            .editor = editor,
            .settings = settings,
            .unsupported = .{ .settings = settings, .configuration_service = config, .trust = trust, .marker_service = editor.marker_service },
            .workspace = if (settings.configuration_target == .WORKSPACE) .{ .settings = settings, .marker_service = editor.marker_service } else null,
            .delayer = .init(self, renderDelayed, 200),
        };
        errdefer self.dispose();
        try self.attachWindow();
        self.window = try editor.on_did_change_window.listenSignal(self, attachWindow);
        self.content = try settings.on_did_change_groups.listenSignal(self, delayedRender);
        self.cursor = try editor.on_did_change_cursor_position.listenSignal(self, renderEdit);
        if (config.on_did_change_configuration) |changes| self.defaults = try changes.listenDisposable(self, configurationChanged);
        try self.render();
        return self;
    }

    fn attachWindow(self: *UserSettingsRenderer) !void {
        if (self.editor.window_queue) |queue| self.delayer.attachWindow(queue);
    }

    fn configurationChanged(change: configuration.Change, self: *UserSettingsRenderer) !void {
        if (change.source == .DEFAULT) try self.delayedRender();
    }

    fn delayedRender(self: *UserSettingsRenderer) !void {
        self.delayer.schedule(timers.nowMs(self.editor.clockIo()), null);
    }

    fn renderDelayed(self: *UserSettingsRenderer) void {
        if (self.editor.getModel() == self.settings.model) self.render() catch |err| self.editor.setMessage("Settings: {s}", .{@errorName(err)});
    }

    fn renderEdit(self: *UserSettingsRenderer) !void {
        try self.edit.render(self.editor, &self.unsupported);
    }

    pub fn render(self: *UserSettingsRenderer) !void {
        try self.renderEdit();
        try self.unsupported.render();
        if (self.workspace) |*workspace| try workspace.render();
    }

    pub fn setMarkerService(self: *UserSettingsRenderer, service: ?*MarkerService) !void {
        try self.unsupported.remove();
        self.unsupported.marker_service = service;
        if (self.workspace) |*workspace| {
            try workspace.remove();
            workspace.marker_service = service;
        }
        try self.render();
    }

    fn dispose(self: *UserSettingsRenderer) void {
        self.delayer.cancel();
        inline for (.{ self.content, self.defaults, self.cursor, self.window }) |listener| if (listener) |l| l.dispose();
        self.unsupported.remove() catch {};
        if (self.workspace) |*workspace| workspace.remove() catch {};
        self.edit.setLine(self.settings, null) catch {};
    }

    pub fn deinit(self: *UserSettingsRenderer) void {
        self.dispose();
        self.editor.allocator.destroy(self);
    }
};

pub const EditSettingRenderer = struct {
    options: model_mod.ModelDecorationOptions = model_mod.ModelDecorationOptions.init("settings.cog", .NeverGrowsWhenTypingAtEdges),
    ids: []u64 = &.{},

    fn render(self: *EditSettingRenderer, editor: *Editor, renderer: *UnsupportedSettingsRenderer) !void {
        const line = editor.modelCursorPosition().lineNumber;
        const settings = renderer.settings;
        for (try settings.settingsGroups()) |group| {
            for (group.sections) |section| {
                for (section.settings) |entry| {
                    if (entry.range.startLineNumber > line or entry.range.endLineNumber < line) continue;
                    const candidates = if (entry.overrides.len > 0) entry.overrides else &[_]Setting{entry};
                    for (candidates) |setting| {
                        if (setting.range.startLineNumber > line or setting.range.endLineNumber < line) continue;
                        const property = settings.registry.properties.get(setting.key) orelse continue;
                        if (property.policy != null and renderer.configuration_service.inspect(setting.key, .{}).policy != null) continue;
                        if (!std.mem.eql(u8, property.value_type, "boolean") and property.enum_values == null) continue;
                        if (settings.configuration_target == .WORKSPACE_FOLDER and property.scope != .RESOURCE and property.scope != .LANGUAGE_OVERRIDABLE) continue;
                        const target = setting.value_range.startLineNumber;
                        const decorations = try settings.model.getLineDecorations(target, 0, false);
                        defer settings.model.getAllocator().free(decorations);
                        for (decorations) |decoration| {
                            const class = decoration.options.glyphMarginClassName orelse continue;
                            if (!std.mem.eql(u8, class, "settings-cog")) return self.setLine(settings, null);
                        }
                        return self.setLine(settings, target);
                    }
                }
            }
        }
        try self.setLine(settings, null);
    }

    fn setLine(self: *EditSettingRenderer, settings: *SettingsEditorModel, line: ?usize) !void {
        if (line == null and self.ids.len == 0) return;
        self.options.glyphMarginClassName = "settings-cog";
        self.options.isWholeLine = true;
        self.options.showIfCollapsed = true;
        const deltas: []const model_mod.ModelDeltaDecoration = if (line) |n| &.{.{ .range = Range.init(n, 1, n, 1), .options = &self.options }} else &.{};
        const ids = try settings.model.deltaDecorations(self.ids, deltas, 0x53455454);
        settings.model.getAllocator().free(self.ids);
        self.ids = ids;
    }
};

pub const UnsupportedSettingsRenderer = struct {
    pub const owner = "UnsupportedSettingsRenderer";
    settings: *SettingsEditorModel,
    configuration_service: configuration.IConfigurationService,
    trust: Trust,
    marker_service: ?*MarkerService,

    pub fn render(self: *UnsupportedSettingsRenderer) !void {
        const service = self.marker_service orelse return;
        var arena = std.heap.ArenaAllocator.init(self.settings.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const data = try self.generateMarkerData(a);
        const resource = try markers.Resource.fromUri(a, self.settings.model.uri());
        if (data.len > 0) {
            try service.changeOne(owner, resource, data, null);
        } else try service.remove(owner, &.{resource});
    }

    pub fn remove(self: *UnsupportedSettingsRenderer) !void {
        const service = self.marker_service orelse return;
        try removeMarkers(service, owner, self.settings);
    }

    fn generateMarkerData(self: *UnsupportedSettingsRenderer, a: Allocator) ![]const Data {
        var data: std.ArrayList(Data) = .empty;
        for (try self.settings.settingsGroups()) |group| {
            for (group.sections) |section| {
                for (section.settings) |setting| {
                    if (registry.isOverrideProperty(setting.key)) {
                        try self.handleOverrides(setting.overrides, a, &data);
                        continue;
                    }
                    if (self.settings.workspace_configuration and std.mem.eql(u8, setting.key, "mcp")) continue;
                    const property = self.settings.registry.properties.get(setting.key) orelse {
                        try data.append(a, unknown(setting));
                        continue;
                    };
                    if (property.tags) |tags| {
                        if (hasTag(tags, "preview")) {
                            try data.append(a, marker(setting, preferences.PREVIEW_INDICATOR_DESCRIPTION, .hint));
                        } else if (hasTag(tags, "experimental")) {
                            try data.append(a, marker(setting, preferences.EXPERIMENTAL_INDICATOR_DESCRIPTION, .hint));
                        }
                    }
                    if (property.policy != null and self.settings.configuration_target != .DEFAULT) {
                        if (self.configuration_service.inspect(setting.key, .{}).policy) |policy| {
                            const message = if (property.policy_value_description) |describe| try describe(a, policy.*, try self.settings.settingValue(a, setting)) else null;
                            try data.append(a, marker(setting, message orelse "This setting cannot be applied because it is configured in the system policy.", .unnecessary));
                            continue;
                        }
                    }
                    const target = self.settings.configuration_target;
                    if (target == .WORKSPACE or target == .WORKSPACE_FOLDER) {
                        switch (property.scope) {
                            .APPLICATION, .APPLICATION_MACHINE => try data.append(a, marker(setting, "This setting has an application scope and can only be set in the settings file from the Default profile.", .unnecessary)),
                            .MACHINE => try data.append(a, marker(setting, "This setting can only be applied in user settings in local window or in remote settings in remote window.", .unnecessary)),
                            .WINDOW => if (target == .WORKSPACE_FOLDER) try data.append(a, marker(setting, "This setting cannot be applied in this workspace. It will be applied when you open the containing workspace folder directly.", .unnecessary)),
                            else => {},
                        }
                        if (!self.trust.isWorkspaceTrusted() and property.restricted)
                            try data.append(a, marker(setting, "This setting can only be applied in a trusted workspace.", .warning));
                    }
                }
            }
        }
        return data.items;
    }

    fn handleOverrides(self: *UnsupportedSettingsRenderer, overrides: []const Setting, a: Allocator, data: *std.ArrayList(Data)) !void {
        for (overrides) |setting| {
            if (self.settings.registry.properties.get(setting.key)) |property| {
                if (property.scope != .LANGUAGE_OVERRIDABLE)
                    try data.append(a, marker(setting, "This setting cannot be applied because it is not registered as language override setting.", .unnecessary));
            } else try data.append(a, unknown(setting));
        }
    }

    fn hasTag(tags: []const []const u8, tag: []const u8) bool {
        for (tags) |t| if (std.mem.eql(u8, t, tag)) return true;
        return false;
    }

    fn unknown(setting: Setting) Data {
        return marker(setting, "Unknown Configuration Setting", .unnecessary);
    }

    fn marker(setting: Setting, message: []const u8, kind: enum { hint, unnecessary, warning }) Data {
        return .{
            .message = message,
            .severity = if (kind == .warning) markers.MarkerSeverity.Warning else markers.MarkerSeverity.Hint,
            .tags = if (kind == .unnecessary) &.{markers.MarkerTag.unnecessary} else &.{},
            .start_line_number = @intCast(setting.range.startLineNumber),
            .start_column = @intCast(setting.range.startColumn),
            .end_line_number = @intCast(setting.range.endLineNumber),
            .end_column = @intCast(setting.range.endColumn),
        };
    }
};

fn removeMarkers(service: *MarkerService, owner: []const u8, settings: *SettingsEditorModel) !void {
    var resource = try markers.Resource.fromUri(settings.allocator, settings.model.uri());
    defer resource.deinit(settings.allocator);
    try service.remove(owner, &.{resource});
}

pub const WorkspaceConfigurationRenderer = struct {
    pub const owner = "WorkspaceConfigurationRenderer";
    const supported_keys = [_][]const u8{ "folders", "tasks", "launch", "mcp", "extensions", "settings", "remoteAuthority", "transient" };

    settings: *SettingsEditorModel,
    marker_service: ?*MarkerService,

    pub fn render(self: *WorkspaceConfigurationRenderer) !void {
        const service = self.marker_service orelse return;
        if (!self.settings.workspace_configuration) return;
        _ = try self.settings.settingsGroups();
        var data: std.ArrayList(Data) = .empty;
        const a = self.settings.allocator;
        defer data.deinit(a);
        for (self.settings.configuration_groups) |group| {
            for (group.sections) |section| {
                entries: for (section.settings) |setting| {
                    for (supported_keys) |key| if (std.mem.eql(u8, setting.key, key)) continue :entries;
                    try data.append(a, UnsupportedSettingsRenderer.marker(setting, "Unsupported Property", .unnecessary));
                }
            }
        }
        if (data.items.len == 0) return self.remove();
        var resource = try markers.Resource.fromUri(a, self.settings.model.uri());
        defer resource.deinit(a);
        try service.changeOne(owner, resource, data.items, null);
    }

    pub fn remove(self: *WorkspaceConfigurationRenderer) !void {
        if (!self.settings.workspace_configuration) return;
        try removeMarkers(self.marker_service orelse return, owner, self.settings);
    }
};
