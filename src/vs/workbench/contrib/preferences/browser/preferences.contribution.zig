// Port of the Settings editor commands from
// `src/vs/workbench/contrib/preferences/browser/preferences.contribution.ts`.
//
// The terminal registers the same command ids, titles, categories and the
// `Ctrl+,` keybinding. Query/`options` arguments are accepted by the command
// palette's generic argument path but the terminal palette does not pass typed
// settings options yet; the pane's own search box covers that interaction.
const std = @import("std");
const actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const preferences = @import("../../../services/preferences/common/preferences.zig");
const keybindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const keyCodes = @import("../../../../base/common/keyCodes.zig");
const code_editor_service = @import("../../../../editor/browser/services/codeEditorService.zig");
const settings = @import("settingsEditor2.zig");
const CommandArgument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
const clear_id = @import("../common/preferences.zig").SETTINGS_EDITOR_COMMAND_CLEAR_SEARCH_RESULTS;
const Expr = @import("../../../../platform/contextkey/common/contextkey.zig").Expr;
const in_settings: Expr = .{ .Defined = preferences.CONTEXT_SETTINGS_EDITOR };
const in_search: Expr = .{ .Defined = preferences.CONTEXT_SETTINGS_SEARCH_FOCUS };
// The terminal Settings input handles suggestions locally, after global
// bindings. Give its Escape handler the precedence of VS Code's hideSuggestWidget.
const no_suggestions: Expr = .{ .Not = "suggestWidgetVisible" };
// Yield Escape to the modal when the search field is already empty.
const search_has_value: Expr = .{ .Defined = "settingsSearchHasValue" };
const clear_search_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &in_search, &no_suggestions, &search_has_value }) };

const open_settings_id = "workbench.action.openSettings";
const open_settings_keybinding = keybindings.IKeybindingRule{
    .id = open_settings_id,
    .weight = @backingInt(keybindings.KeybindingWeight.WorkbenchContrib),
    .bindings = .{ .primary = keyCodes.KeyMod.CtrlCmd | @as(u32, @intCast(@backingInt(keyCodes.KeyCode.Comma))) },
};

pub const preferences_actions = [_]actions.Action2{
    .{
        .command = .{ .id = open_settings_id, .title = "Settings", .category = "Preferences" },
        .f1 = true,
        .keybindings = &.{open_settings_keybinding},
        .menus = &.{.{ .id = actions.menu_ids.GlobalActivity, .group = "2_configuration", .order = 2 }},
        .context = @constCast(&{}),
        .run_fn = openSettings,
        .run_with_argument_fn = openSettingsWithArgument,
    },
    .{
        .command = .{ .id = "workbench.action.openSettings2", .title = "Open Settings (UI)", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openSettingsUi,
    },
    .{
        .command = .{ .id = "workbench.action.openSettingsFromJson", .title = "Open Setting Under Cursor in Settings UI", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openSettingsFromJson,
    },
    .{
        .command = .{ .id = "workbench.action.openGlobalSettings", .title = "Open User Settings", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openGlobalSettings,
    },
    .{
        .command = .{ .id = "workbench.action.openSettingsJson", .title = "Open User Settings (JSON)", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openSettingsJson,
    },
    .{
        .command = .{ .id = "workbench.action.openDefaultSettings", .title = "Open Default Settings", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openDefaultSettings,
    },
    .{
        .command = .{ .id = "workbench.action.openWorkspaceSettings", .title = "Open Workspace Settings", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openWorkspaceSettings,
    },
    .{
        .command = .{ .id = "workbench.action.openWorkspaceSettingsFile", .title = "Open Workspace Settings (JSON)", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openWorkspaceSettingsJson,
    },
    .{
        .command = .{ .id = "workbench.action.openGlobalKeybindingsFile", .title = "Open Keyboard Shortcuts (JSON)", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openGlobalKeybindingsFile,
    },
    .{
        .command = .{ .id = "workbench.action.openDefaultKeybindingsFile", .title = "Open Default Keyboard Shortcuts (JSON)", .category = "Preferences" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = openDefaultKeybindingsFile,
    },
    .{
        .command = .{ .id = clear_id, .title = "Clear Settings Search Results", .category = "Preferences", .precondition = &in_settings },
        .f1 = true,
        .keybindings = &.{.{
            .id = clear_id,
            .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib),
            .when = &clear_search_when,
            .bindings = .{ .primary = @backingInt(keyCodes.KeyCode.Escape) },
        }},
        .context = @constCast(&{}),
        .run_fn = clearSearchResults,
    },
};

fn clearSearchResults(_: *anyopaque, accessor: ServicesAccessor) !void {
    const editors = try accessor.get(@import("../../../services/editor/common/editorService.zig").editor_service_id);
    const pane = editors.activeEditorPane() orelse return;
    if (!std.mem.eql(u8, pane.getId(), settings.SettingsEditor2.ID)) return;
    if (settings.fromTab(@ptrCast(@alignCast(pane.context)))) |editor| try editor.clearSearchResults();
}

fn service(accessor: ServicesAccessor) !*preferences.IPreferencesService {
    return try accessor.get(preferences.preferences_service_id);
}

fn openSettings(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openSettings(.{});
}

fn openSettingsWithArgument(_: *anyopaque, accessor: ServicesAccessor, argument: CommandArgument) !void {
    const preferences_service = try service(accessor);
    const query = argument.as([]const u8);
    try preferences_service.openSettings(.{ .query = if (query) |value| value.* else null });
}

fn openSettingsUi(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openSettings(.{ .json_editor = false });
}

/// Extracts the setting key on a settings.json line at the given one-based
/// column. Only quoted keys followed by a colon count. The returned slice
/// borrows `line`.
pub fn settingKeyAtLine(line: []const u8, column: usize) ?[]const u8 {
    var index: usize = 0;
    var first: ?[]const u8 = null;
    var at_cursor: ?[]const u8 = null;
    while (index < line.len) {
        if (line[index] == '/' and index + 1 < line.len and line[index + 1] == '/') break;
        if (line[index] != '"') {
            index += 1;
            continue;
        }
        const start = index + 1;
        index = start;
        while (index < line.len and line[index] != '"') index += 1;
        if (index >= line.len) break;
        const end = index;
        index += 1;
        var after = index;
        while (after < line.len and (line[after] == ' ' or line[after] == '\t')) after += 1;
        if (after >= line.len or line[after] != ':') continue;
        const key = line[start..end];
        if (first == null) first = key;
        const column_zero = if (column > 0) column - 1 else 0;
        if (column_zero >= start - 1 and column_zero <= end) at_cursor = key;
    }
    return at_cursor orelse first;
}

fn openSettingsFromJson(_: *anyopaque, accessor: ServicesAccessor) !void {
    const editors = try accessor.get(code_editor_service.code_editor_service_id);
    const editor = editors.getActiveCodeEditor() orelse return;
    const model = editor.getModel() orelse return;
    const contribution = editor.getContribution(SettingsEditorContribution) orelse return;
    if (contribution.current_renderer == null) return;
    const selection = editor.getSelection();
    const line = model.getLineContent(selection.positionLineNumber) catch return;
    defer line.deinit();
    const key = settingKeyAtLine(line.items, selection.positionColumn) orelse return;
    var query_buf: [512]u8 = undefined;
    const query = std.fmt.bufPrint(&query_buf, "@id:{s}", .{key}) catch return;
    const preferences_service = try service(accessor);
    try preferences_service.openSettings(.{ .query = query, .from_active_group = true });
}

fn openGlobalSettings(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openSettings(.{ .target = .USER_LOCAL });
}

fn openSettingsJson(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openSettings(.{ .json_editor = true });
}

fn openDefaultSettings(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openDefaultSettings();
}

fn openWorkspaceSettings(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openSettings(.{ .target = .WORKSPACE });
}

fn openWorkspaceSettingsJson(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openSettings(.{ .target = .WORKSPACE, .json_editor = true });
}

fn openGlobalKeybindingsFile(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openGlobalKeybindingSettings(true);
}

fn openDefaultKeybindingsFile(_: *anyopaque, accessor: ServicesAccessor) !void {
    const preferences_service = try service(accessor);
    try preferences_service.openDefaultKeybindingsFile();
}

test "settingKeyAtLine: finds keys and ignores values/comments" {
    try std.testing.expectEqualStrings("editor.tabSize", settingKeyAtLine("    \"editor.tabSize\": 4", 6).?);
    try std.testing.expectEqualStrings("editor.tabSize", settingKeyAtLine("\"editor.tabSize\": 4", 1).?);
    try std.testing.expect(settingKeyAtLine("    \"value\"", 6) == null);
    try std.testing.expect(settingKeyAtLine("// \"editor.tabSize\": 4", 6) == null);
    try std.testing.expectEqualStrings("files.exclude", settingKeyAtLine("    \"files.exclude\": {", 7).?);
}

const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const workspace_context = @import("../../../services/workspaces/common/workspaceContextService.zig");
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const UserSettingsRenderer = @import("preferencesRenderers.zig").UserSettingsRenderer;

/// The editor owns the contribution across model replacements. The terminal
/// can install language services after opening the first editor.
pub const SettingsEditorContribution = struct {
    pub const ID = "editor.contrib.settings";
    editor: *Editor,
    service: preferences.IPreferencesService = undefined,
    workspace: *workspace_context.WorkspaceContextService = undefined,
    config: configuration.IConfigurationService = undefined,
    services_listener: ?Subscription = null,
    current_renderer: ?*UserSettingsRenderer = null,
    model_listener: ?Subscription = null,
    workspace_listener: ?Subscription = null,
    profile_listener: ?Subscription = null,
    language_listener: ?Subscription = null,

    pub fn create(editor: *Editor) !*SettingsEditorContribution {
        const self = try editor.allocator.create(SettingsEditorContribution);
        self.* = .{ .editor = editor };
        errdefer self.dispose();
        self.services_listener = try editor.on_did_change_contribution_services.listenSignal(self, bindServices);
        try self.bindServices();
        return self;
    }

    fn bindServices(self: *SettingsEditorContribution) !void {
        self.detachServices();
        const services = self.editor.contribution_services orelse return;
        try services.invokeFunction(bind, .{self});
    }

    fn bind(accessor: ServicesAccessor, self: *SettingsEditorContribution) !void {
        const prefs = try accessor.get(preferences.preferences_service_id);
        self.service = prefs.*;
        self.workspace = try accessor.get(workspace_context.workspace_context_service_id);
        self.config = (try accessor.get(configuration.configuration_service_id)).*;
        errdefer self.detachServices();
        try self.createPreferencesRenderer();
        self.model_listener = try self.editor.on_did_change_model.listenSignal(self, createPreferencesRenderer);
        self.workspace_listener = try self.workspace.on_did_change_workbench_state.listenSignal(self, createPreferencesRenderer);
        if (prefs.on_did_change_settings_resource) |event| self.profile_listener = try event.listenSignal(self, createPreferencesRenderer);
        self.language_listener = try self.editor.on_did_change_language_features.listenSignal(self, changeLanguageServices);
    }

    fn changeLanguageServices(self: *SettingsEditorContribution) !void {
        const renderer = self.current_renderer orelse return;
        try renderer.setMarkerService(self.editor.marker_service);
    }

    fn clear(self: *SettingsEditorContribution) void {
        if (self.current_renderer) |renderer| {
            self.current_renderer = null;
            const settings_model = renderer.settings;
            renderer.deinit();
            settings_model.deinit();
        }
    }

    fn createPreferencesRenderer(self: *SettingsEditorContribution) !void {
        self.clear();
        const model = self.editor.getModel() orelse return;
        var scratch = std.heap.ArenaAllocator.init(self.editor.allocator);
        defer scratch.deinit();
        const path = try @import("../../../../base/common/stdUri.zig").path(model.uri(), scratch.allocator());
        if (!std.mem.endsWith(u8, path, ".json") and !std.mem.endsWith(u8, path, ".code-workspace")) return;
        const settings_model = try self.service.createPreferencesEditorModel(model) orelse return;
        errdefer settings_model.deinit();
        self.current_renderer = try UserSettingsRenderer.init(self.editor, settings_model, self.config, .{ .io = self.editor.io, .workspace = self.workspace });
    }

    fn detachServices(self: *SettingsEditorContribution) void {
        inline for (.{ self.model_listener, self.workspace_listener, self.profile_listener, self.language_listener }) |listener| if (listener) |l| l.dispose();
        self.model_listener = null;
        self.workspace_listener = null;
        self.profile_listener = null;
        self.language_listener = null;
        self.clear();
    }
    pub fn dispose(self: *SettingsEditorContribution) void {
        if (self.services_listener) |listener| listener.dispose();
        self.detachServices();
        self.editor.allocator.destroy(self);
    }
};
