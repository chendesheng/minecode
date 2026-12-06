// Port of `src/vs/workbench/services/preferences/common/preferencesEditorInput.ts`
// for the Settings editor pane.
//
// The terminal input carries the resolved services the panel needs instead of
// resolving them from a global instantiation service: the settings editor is
// opened by the editor service, which has no service collection. The model is
// owned by the preferences service and shared by every input instance.
const std = @import("std");
const Allocator = std.mem.Allocator;
const editor_input = @import("../../../common/editor/editorInput.zig");
const EditorInput = editor_input.EditorInput;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const preferences = @import("./preferences.zig");
const preferencesModels = @import("./preferencesModels.zig");
const workspace_context = @import("../../workspaces/common/workspaceContextService.zig");
const editor_service = @import("../../editor/common/editorService.zig");
const clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig");
const context_menu = @import("../../../../platform/contextview/browser/contextMenuService.zig");

pub const SettingsEditor2Input = struct {
    pub const ID = "workbench.input.settings2";
    pub const RESOURCE = "vscode-settings://settingseditor";

    allocator: Allocator,
    base: EditorInput,
    model: *preferencesModels.Settings2EditorModel,
    configuration: configuration.IConfigurationService,
    workspace: ?*workspace_context.WorkspaceContextService,
    editor_service: editor_service.IEditorService,
    /// Editable user settings file (the last profile path), used by the
    /// "Edit in JSON" fallback for complex setting values.
    settings_paths: ?*const []const []const u8 = null,
    clipboard: ?clipboard.IClipboardService = null,
    context_menu: ?context_menu.IContextMenuService = null,
    /// Read-only default settings view (`workbench.action.openDefaultSettings`).
    show_defaults: bool = false,
    defaults: ?*@import("./preferencesModels.zig").DefaultSettings = null,
    pending_query: ?[]u8 = null,
    pending_target: preferences.SettingsTarget = .user,

    pub fn init(
        allocator: Allocator,
        model: *preferencesModels.Settings2EditorModel,
        config: configuration.IConfigurationService,
        workspace: ?*workspace_context.WorkspaceContextService,
        editors: editor_service.IEditorService,
    ) !*SettingsEditor2Input {
        const self = try allocator.create(SettingsEditor2Input);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .base = EditorInput.init(allocator, ID),
            .model = model,
            .configuration = config,
            .workspace = workspace,
            .editor_service = editors,
        };
        self.base.impl = self;
        self.base.name = "Settings";
        self.base.resource = RESOURCE;
        self.base.capabilities = 0;
        self.base.matches_fn = matches;
        return self;
    }

    fn matches(_: *EditorInput, other: *EditorInput) bool {
        return std.mem.eql(u8, other.type_id, ID);
    }

    pub fn interface(self: *SettingsEditor2Input) EditorInput {
        return self.base;
    }

    pub fn settingsPath(self: *const SettingsEditor2Input) ?[]const u8 {
        const paths = (self.settings_paths orelse return null).*;
        return if (paths.len > 0) paths[paths.len - 1] else null;
    }

    pub fn setOptions(self: *SettingsEditor2Input, query: ?[]const u8, target: preferences.SettingsTarget) !void {
        if (self.pending_query) |old| self.allocator.free(old);
        self.pending_query = if (query) |text| try self.allocator.dupe(u8, text) else null;
        self.pending_target = target;
    }

    pub fn deinit(self: *SettingsEditor2Input) void {
        if (self.pending_query) |query| self.allocator.free(query);
        self.base.deinit();
        self.allocator.destroy(self);
    }
};
