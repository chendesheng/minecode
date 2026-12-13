// Port of the editable settings and keybindings paths in
// `src/vs/workbench/services/preferences/browser/preferencesService.ts`.
//
// Terminal profile adaptation: the last configured settings/keybindings path is
// editable, preceding VS Code profile paths are read-only inputs.
//
// The service owns one cached `SettingsEditor2Input` and one cached
// `Settings2EditorModel`, like upstream. The input carries the services the
// pane needs because the terminal editor service has no instantiation service.
// Default-settings split editors, remote profiles and the settings JSON schema
// remain follow-up work.
const std = @import("std");
const IPreferencesService = @import("../common/preferences.zig").IPreferencesService;
const preferences = @import("../common/preferences.zig");
const preferencesModels = @import("../common/preferencesModels.zig");
const preferencesInput = @import("../common/preferencesEditorInput.zig");
const editor_service = @import("../../editor/common/editorService.zig");
const IEditorService = editor_service.IEditorService;
const TextFileService = @import("../../textfile/common/textFileService.zig").TextFileService;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const registry_mod = @import("../../../../platform/configuration/common/configurationRegistry.zig");
const workspace_context = @import("../../workspaces/common/workspaceContextService.zig");
const clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig");
const context_menu = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const text_resource_input = @import("../../../common/editor/textResourceEditorInput.zig");

const std_uri = @import("../../../../base/common/stdUri.zig");
const workspace_config = @import("../../configuration/common/configuration.zig");
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const ResourceEvent = @import("../../../../base/common/event.zig").Emitter(void);

const empty_editable_settings_content = "{\n}\n";
const empty_keybindings_content = "[\n]\n";

pub const DefaultKeybindingsContent = struct {
    context: *anyopaque,
    get: *const fn (*anyopaque, std.mem.Allocator) anyerror![]u8,
};

pub const PreferencesService = struct {
    allocator: std.mem.Allocator,
    editor_service: *const IEditorService,
    text_file_service: *TextFileService,
    settings_paths: *const []const []const u8,
    keybindings_paths: *const []const []const u8,
    configuration: ?configuration.IConfigurationService = null,
    registry: ?*registry_mod.ConfigurationRegistry = null,
    workspace: ?*workspace_context.WorkspaceContextService = null,
    clipboard: ?clipboard.IClipboardService = null,
    context_menu: ?context_menu.IContextMenuService = null,
    /// Host capability: the workbench serializes its two keybinding hosts.
    default_keybindings_content: ?DefaultKeybindingsContent = null,
    io: ?std.Io = null,
    cached_defaults: ?*preferencesModels.DefaultSettings = null,
    cached_model: ?*preferencesModels.Settings2EditorModel = null,
    cached_input: ?*preferencesInput.SettingsEditor2Input = null,
    /// The generated defaults are a stable, read-only virtual resource. Cache
    /// the input so reopening the command focuses the existing model instead
    /// of registering the same resource twice (the settings input does the
    /// same).
    cached_default_keybindings_input: ?*text_resource_input.TextResourceEditorInput = null,

    on_did_change_settings_resource: ?ResourceEvent = null,

    pub fn interface(self: *PreferencesService) IPreferencesService {
        if (self.on_did_change_settings_resource == null) self.on_did_change_settings_resource = .init(self.allocator);
        return .{
            .context = self,
            .on_did_change_settings_resource = &self.on_did_change_settings_resource.?,
            .create_preferences_editor_model_fn = struct {
                fn create(ctx: *anyopaque, model: *TextModel) !?*preferencesModels.SettingsEditorModel {
                    const service: *PreferencesService = @ptrCast(@alignCast(ctx));
                    return service.createPreferencesEditorModel(model);
                }
            }.create,
            .open_user_settings_fn = struct {
                fn run(context: *anyopaque) !void {
                    const service: *PreferencesService = @ptrCast(@alignCast(context));
                    try service.openUserSettings();
                }
            }.run,
            .open_global_keybinding_settings_fn = struct {
                fn run(context: *anyopaque, textual: bool) !void {
                    const service: *PreferencesService = @ptrCast(@alignCast(context));
                    try service.openGlobalKeybindingSettings(textual);
                }
            }.run,
            .open_settings_fn = struct {
                fn run(context: *anyopaque, options: preferences.ISettingsEditorOptions) !void {
                    const service: *PreferencesService = @ptrCast(@alignCast(context));
                    try service.openSettings(options);
                }
            }.run,
            .open_settings_json_fn = struct {
                fn run(context: *anyopaque) !void {
                    const service: *PreferencesService = @ptrCast(@alignCast(context));
                    try service.openSettingsJson();
                }
            }.run,
            .open_default_settings_fn = struct {
                fn run(context: *anyopaque) !void {
                    const service: *PreferencesService = @ptrCast(@alignCast(context));
                    try service.openDefaultSettings();
                }
            }.run,
            .open_default_keybindings_file_fn = struct {
                fn run(context: *anyopaque) !void {
                    const service: *PreferencesService = @ptrCast(@alignCast(context));
                    try service.openDefaultKeybindingsFile();
                }
            }.run,
        };
    }

    pub fn deinit(self: *PreferencesService) void {
        if (self.on_did_change_settings_resource) |*event| event.deinit();
        if (self.cached_default_keybindings_input) |input| input.destroy();
        self.cached_default_keybindings_input = null;
        if (self.cached_input) |input| input.deinit();
        if (self.cached_model) |model| model.deinit();
        if (self.cached_defaults) |defaults| defaults.deinit();
        self.cached_input = null;
        self.cached_model = null;
        self.cached_defaults = null;
    }

    /// The editor already owns the resolved text model. Match its full URI
    /// against the configured profile layers and current workspace resources.
    pub fn createPreferencesEditorModel(self: *PreferencesService, model: *TextModel) !?*preferencesModels.SettingsEditorModel {
        const registry = self.registry orelse return null;
        const uri = model.uri();
        if (!std.mem.eql(u8, uri.scheme, "file")) return null;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const key = try std_uri.resourceKey(a, uri);
        for (self.settings_paths.*) |path| {
            if (try self.matchesResource(a, key, path))
                return try preferencesModels.SettingsEditorModel.init(self.allocator, model, registry, .USER_LOCAL, false);
        }
        const workspace = self.workspace orelse return null;
        const current = workspace.getWorkspace();
        const folder = switch (workspace.getWorkbenchState()) {
            .EMPTY => return null,
            .FOLDER => &current.folders.items[0],
            .WORKSPACE => blk: {
                if (try self.matchesResource(a, key, current.configuration.?))
                    return try preferencesModels.SettingsEditorModel.init(self.allocator, model, registry, .WORKSPACE, true);
                break :blk workspace.getWorkspaceFolder(try std_uri.fsPath(uri, a)) orelse return null;
            },
        };
        const path = try workspace_config.folderSettingsPath(a, folder.resource);
        if (!try self.matchesResource(a, key, path)) return null;
        const target: configuration.ConfigurationTarget = if (current.configuration == null) .WORKSPACE else .WORKSPACE_FOLDER;
        return try preferencesModels.SettingsEditorModel.init(self.allocator, model, registry, target, false);
    }

    fn matchesResource(self: *PreferencesService, a: std.mem.Allocator, key: []const u8, path: []const u8) !bool {
        const absolute = if (self.io) |io| try @import("../../../../editor/common/services/editorDocument.zig").modelResourcePath(a, io, path) else path;
        return std.mem.eql(u8, key, try std_uri.resourceKeyFromComponents(a, .{ .scheme = "file", .path = absolute }));
    }

    pub fn createSettings2EditorModel(self: *PreferencesService) !*preferencesModels.Settings2EditorModel {
        if (self.cached_model) |model| return model;
        const registry = self.registry orelse return error.PreferencesServiceUnavailable;
        if (self.cached_defaults == null) {
            self.cached_defaults = try preferencesModels.DefaultSettings.init(self.allocator, registry);
        }
        self.cached_model = try preferencesModels.Settings2EditorModel.init(self.allocator, self.cached_defaults.?, true);
        self.cached_defaults = null;
        return self.cached_model.?;
    }

    fn ensureInput(self: *PreferencesService) !*preferencesInput.SettingsEditor2Input {
        if (self.cached_input) |input| return input;
        const model = try self.createSettings2EditorModel();
        const config = self.configuration orelse return error.PreferencesServiceUnavailable;
        self.cached_input = try preferencesInput.SettingsEditor2Input.init(self.allocator, model, config, self.workspace, self.editor_service.*);
        self.cached_input.?.settings_paths = self.settings_paths;
        self.cached_input.?.clipboard = self.clipboard;
        self.cached_input.?.context_menu = self.context_menu;
        return self.cached_input.?;
    }

    /// Opens the Settings editor. `json_editor` keeps the JSON-file behavior;
    /// the default follows `workbench.settings.editor` like upstream.
    pub fn openSettings(self: *PreferencesService, options: preferences.ISettingsEditorOptions) !void {
        const json_editor = options.query == null and (options.json_editor orelse self.prefersJsonEditor());
        const group = self.getEditorGroupFromOptions(options);
        if (json_editor) return self.doOpenSettingsJson(group);
        const target = try self.targetFromOptions(options);
        const query = if (options.reveal_setting) |reveal| try std.fmt.allocPrint(self.allocator, "@id:{s}", .{reveal.key}) else options.query;
        defer if (options.reveal_setting != null and query != null) self.allocator.free(query.?);
        const input = try self.ensureInput();
        input.show_defaults = false;
        input.defaults = null;
        try input.setOptions(query, target);
        try self.editor_service.openEditorInput(&input.base, .{ .preferred_group = group });
    }

    fn getEditorGroupFromOptions(self: *PreferencesService, options: preferences.ISettingsEditorOptions) editor_service.PreferredGroup {
        if (options.from_active_group and !options.open_to_side) return .source;
        const mode = if (self.configuration) |config| config.getString(editor_service.USE_MODAL_EDITOR_SETTING) else null;
        if (!std.mem.eql(u8, mode orelse "some", "off")) return .modal;
        return if (options.open_to_side) .side else .active;
    }

    /// Opens the read-only default settings view. The terminal renders the
    /// generated default JSONC in the Settings tab instead of a web split
    /// editor; the content source is the same `DefaultSettings` model.
    pub fn openDefaultSettings(self: *PreferencesService) !void {
        const input = try self.ensureInput();
        const defaults = if (self.cached_model) |model| model.defaults else self.cached_defaults;
        input.show_defaults = true;
        input.defaults = defaults;
        try self.editor_service.openEditorInput(&input.base, .{ .pinned = true });
    }

    fn prefersJsonEditor(self: *PreferencesService) bool {
        const config = self.configuration orelse return false;
        const value = config.getValue("workbench.settings.editor") orelse return false;
        return value.* == .string and std.mem.eql(u8, value.string, "json");
    }

    fn targetFromOptions(self: *PreferencesService, options: preferences.ISettingsEditorOptions) !preferences.SettingsTarget {
        const target = options.target orelse .USER_LOCAL;
        return switch (target) {
            .WORKSPACE => .workspace,
            .WORKSPACE_FOLDER => blk: {
                if (options.folder_uri) |folder| break :blk .{ .folder = folder };
                if (self.workspace) |workspace| {
                    if (workspace.getWorkspace().folders.items.len > 0) {
                        break :blk .{ .folder = workspace.getWorkspace().folders.items[0].resource };
                    }
                }
                break :blk .user;
            },
            else => .user,
        };
    }

    pub fn openUserSettings(self: *PreferencesService) !void {
        try self.openSettings(.{ .target = .USER_LOCAL });
    }

    pub fn openSettingsJson(self: *PreferencesService) !void {
        try self.doOpenSettingsJson(self.getEditorGroupFromOptions(.{}));
    }

    fn doOpenSettingsJson(self: *PreferencesService, group: editor_service.PreferredGroup) !void {
        const resource = try editableResource(self.settings_paths.*);
        try self.createIfNotExists(resource, empty_editable_settings_content);
        try self.editor_service.openEditor(resource, .{ .preferred_group = group, .force_text = true });
    }

    /// Opens the read-only defaults as a virtual `vscode://defaultsettings`
    /// resource, mirroring upstream's resource-backed editor without porting
    /// the browser content provider. The generated text is cached with the
    /// input, so a window reload is required after user keybindings change;
    /// upstream updates the open model on `onDidUpdateKeybindings`.
    pub fn openDefaultKeybindingsFile(self: *PreferencesService) !void {
        const source = self.default_keybindings_content orelse return error.DefaultKeybindingsUnavailable;
        if (self.cached_default_keybindings_input == null) {
            const io = self.io orelse return error.DefaultKeybindingsUnavailable;
            const content = try source.get(source.context, self.allocator);
            defer self.allocator.free(content);
            const resource = try std.Uri.parse("vscode://defaultsettings/keybindings.json");
            self.cached_default_keybindings_input = try text_resource_input.TextResourceEditorInput.init(
                self.allocator,
                io,
                "keybindings.json",
                "Default Keybindings",
                content,
                resource,
            );
        }
        try self.editor_service.openTextResource(self.cached_default_keybindings_input.?, .active);
    }

    pub fn openGlobalKeybindingSettings(self: *PreferencesService, textual: bool) !void {
        if (!textual) return error.KeybindingsEditorNotPorted;
        const resource = try editableResource(self.keybindings_paths.*);
        try self.createIfNotExists(resource, empty_keybindings_content);
        try self.editor_service.openEditor(resource, .{ .preferred_group = self.getEditorGroupFromOptions(.{}) });
    }

    fn editableResource(paths: []const []const u8) ![]const u8 {
        if (paths.len == 0) return error.NoConfigPath;
        return paths[paths.len - 1];
    }

    fn createIfNotExists(self: *PreferencesService, resource: []const u8, contents: []const u8) !void {
        const existing = self.text_file_service.read(resource, self.allocator) catch |err| switch (err) {
            error.FileNotFound => return self.text_file_service.write(resource, contents),
            else => return err,
        };
        self.allocator.free(existing);
    }
};
