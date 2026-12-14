// Port of `src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.ts`.
//
// Terminal adaptations:
// - There is no browser `mainWindow`/`onDidRegisterWindow` DOM focus/blur
//   stream; `EditorWordWrapContextKeyTracker` listens to `IEditorService`'s
//   active-editor event plus the active code editor's model/configuration/dispose
//   events, and exposes `update()` for host focus transitions.
// - Per-editor context keys (`isWordWrapMinified`, `isDominatedByLongLines`)
//   are stored on the `Editor` (queried by `EditorScopedContext`) and mirrored
//   into the workbench context key service by `EditorWordWrapContextKeyTracker`
//   so `MenuId.EditorTitle` evaluates them identically to upstream.
const std = @import("std");
const Allocator = std.mem.Allocator;
const key_codes = @import("../../../../base/common/keyCodes.zig");
const event = @import("../../../../base/common/event.zig");
const ICodeEditor = @import("../../../../editor/browser/editorBrowser.zig").ICodeEditor;
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const IDiffEditor = @import("../../../../editor/browser/editorBrowser.zig").IDiffEditor;
const extensions = @import("../../../../editor/browser/editorExtensions.zig");
const code_editor_service_mod = @import("../../../../editor/browser/services/codeEditorService.zig");
const ICodeEditorService = code_editor_service_mod.ICodeEditorService;
const diff_commands = @import("../../../../editor/browser/widget/diffEditor/commands.zig");
const editor_options = @import("../../../../editor/common/config/editorOptions.zig");
const editor_common = @import("../../../../editor/common/editorCommon.zig");
const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const actions = @import("../../../../platform/actions/common/actions.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");
const ServicesAccessor = instantiation.ServicesAccessor;
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const editor_service_mod = @import("../../../services/editor/common/editorService.zig");
const IEditorService = editor_service_mod.IEditorService;

pub const transient_word_wrap_state = "transientWordWrapState";
pub const is_word_wrap_minified_key = "isWordWrapMinified";
pub const is_dominated_by_long_lines_key = "isDominatedByLongLines";
pub const can_toggle_word_wrap_key = "canToggleWordWrap";
pub const editor_word_wrap_key = "editorWordWrap";
pub const TOGGLE_WORD_WRAP_ID = "editor.action.toggleWordWrap";

/// State written/read by the toggle word wrap action and associated with a particular model.
pub const IWordWrapTransientState = struct {
    word_wrap_override: Override,

    pub const Override = enum { on, off };
};

/// Store (in memory) the word wrap state for a particular model.
pub fn writeTransientState(model: *TextModel, state: ?IWordWrapTransientState, code_editor_service: ICodeEditorService) !void {
    const value: code_editor_service_mod.TransientPropertyValue = if (state) |s| switch (s.word_wrap_override) {
        .on => .{ .string = "on" },
        .off => .{ .string = "off" },
    } else .none;
    try code_editor_service.setTransientModelProperty(model, transient_word_wrap_state, value);
}

/// Read (in memory) the word wrap state for a particular model.
pub fn readTransientState(model: *const TextModel, code_editor_service: ICodeEditorService) ?IWordWrapTransientState {
    const value = code_editor_service.getTransientModelProperty(model, transient_word_wrap_state) orelse return null;
    return switch (value) {
        .string => |text| if (std.mem.eql(u8, text, "on"))
            .{ .word_wrap_override = .on }
        else if (std.mem.eql(u8, text, "off"))
            .{ .word_wrap_override = .off }
        else
            null,
        else => null,
    };
}

pub fn canToggleWordWrap(code_editor_service: ICodeEditorService, editor: ?ICodeEditor) bool {
    const active = editor orelse return false;
    if (active.isSimpleWidget()) {
        // in a simple widget...
        return false;
    }
    // Ensure correct word wrap settings
    if (active.getModel() == null) {
        return false;
    }
    if (active.inDiffEditor()) {
        // this editor belongs to a diff editor
        for (code_editor_service.listDiffEditors()) |diff_editor| {
            if (ICodeEditor.same(diff_editor.getOriginalEditor(), active) and !diff_editor.renderSideBySide()) {
                // this editor is the left side of an inline diff editor
                return false;
            }
        }
    }
    return true;
}

/// Port of `ToggleWordWrapAction`.
pub const ToggleWordWrapAction = struct {
    pub const action: actions.Action2 = .{
        .command = .{
            .id = TOGGLE_WORD_WRAP_ID,
            .title = "View: Toggle Word Wrap",
        },
        .f1 = true,
        .keybindings = &.{.{
            .id = TOGGLE_WORD_WRAP_ID,
            .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
            .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyZ) },
        }},
        .context = @constCast(&{}),
        .run_fn = runAction,
    };

    fn runAction(_: *anyopaque, accessor: ServicesAccessor) !void {
        const code_editor_service = (try accessor.get(code_editor_service_mod.code_editor_service_id)).*;
        const editor = code_editor_service.getFocusedCodeEditor() orelse code_editor_service.getActiveCodeEditor() orelse return;
        try runForEditor(code_editor_service, editor);
    }

    pub fn runForEditor(code_editor_service: ICodeEditorService, editor: ICodeEditor) !void {
        if (!canToggleWordWrap(code_editor_service, editor)) {
            return;
        }

        const model = editor.getModel() orelse return;

        // Read the current state
        const transient_state = readTransientState(model, code_editor_service);

        // Compute the new state
        const new_state: ?IWordWrapTransientState = if (transient_state != null)
            null
        else blk: {
            const actual_wrapping_info = editor.getWrappingInfo();
            const override: IWordWrapTransientState.Override = if (actual_wrapping_info.wrapping_column == -1) .on else .off;
            break :blk .{ .word_wrap_override = override };
        };

        // Write the new state
        // (this will cause an event and the controller will apply the state)
        try writeTransientState(model, new_state, code_editor_service);

        // if we are in a diff editor, update the other editor (if possible)
        if (diff_commands.findDiffEditorContainingCodeEditor(code_editor_service, editor)) |diff_editor| {
            const original_editor = diff_editor.getOriginalEditor();
            const modified_editor = diff_editor.getModifiedEditor();
            const other_editor = if (ICodeEditor.same(original_editor, editor)) modified_editor else original_editor;
            if (canToggleWordWrap(code_editor_service, other_editor)) {
                try writeTransientState(other_editor.?.getModel().?, new_state, code_editor_service);
                try diff_editor.refreshWordWrapLayout();
            }
        }
    }
};

/// Port of `ToggleWordWrapController`.
pub const ToggleWordWrapController = struct {
    pub const ID = "editor.contrib.toggleWordWrapController";

    allocator: Allocator,
    editor: *Editor,
    services_listener: ?event.SignalSubscription = null,
    currently_applying_editor_config: bool = false,
    config_listener: ?event.SignalSubscription = null,
    model_listener: ?event.SignalSubscription = null,
    transient_listener: ?event.SignalSubscription = null,

    pub fn create(editor: *Editor) !*ToggleWordWrapController {
        const self = try editor.allocator.create(ToggleWordWrapController);
        self.* = .{ .allocator = editor.allocator, .editor = editor };
        errdefer self.dispose();
        self.syncContextKeys();
        self.config_listener = try editor.on_did_change_configuration.listenDisposable(self, onDidChangeConfiguration);
        self.model_listener = try editor.on_did_change_model.listenDisposable(self, onDidChangeModel);
        self.services_listener = try editor.on_did_change_contribution_services.listenSignal(self, bindService);
        try self.bindService();
        return self;
    }

    fn bindService(self: *ToggleWordWrapController) !void {
        if (self.transient_listener) |listener| listener.dispose();
        self.transient_listener = null;
        const service = self.editor.code_editor_service orelse return;
        if (service.on_did_change_transient_model_property) |emitter| self.transient_listener = try emitter.listenDisposable(self, onDidChangeTransientModelProperty);
        self.ensureWordWrapSettings();
    }

    fn detachListeners(self: *ToggleWordWrapController) void {
        if (self.config_listener) |listener| listener.dispose();
        self.config_listener = null;
        if (self.model_listener) |listener| listener.dispose();
        self.model_listener = null;
        if (self.transient_listener) |listener| listener.dispose();
        self.transient_listener = null;
    }

    pub fn dispose(self: *ToggleWordWrapController) void {
        if (self.services_listener) |listener| listener.dispose();
        self.detachListeners();
        self.allocator.destroy(self);
    }

    fn syncContextKeys(self: *ToggleWordWrapController) void {
        const wrapping_info = self.editor.getWrappingInfo();
        self.editor.is_word_wrap_minified = wrapping_info.is_word_wrap_minified;
        self.editor.is_dominated_by_long_lines = wrapping_info.is_dominated_by_long_lines;
    }

    fn onDidChangeConfiguration(change: editor_options.ConfigurationChangedEvent, self: *ToggleWordWrapController) !void {
        if (!change.hasChanged(.wrappingInfo)) return;
        self.syncContextKeys();
        if (!self.currently_applying_editor_config) {
            // I am not the cause of the word wrap getting changed
            self.ensureWordWrapSettings();
        }
    }

    fn onDidChangeModel(_: editor_common.IModelChangedEvent, self: *ToggleWordWrapController) !void {
        self.syncContextKeys();
        self.ensureWordWrapSettings();
    }

    fn onDidChangeTransientModelProperty(_: *TextModel, self: *ToggleWordWrapController) !void {
        self.ensureWordWrapSettings();
    }

    fn ensureWordWrapSettings(self: *ToggleWordWrapController) void {
        const service = self.editor.code_editor_service orelse return;
        if (!canToggleWordWrap(service, self.editor.interface())) {
            return;
        }

        const model = self.editor.getModel() orelse return;
        const transient_state = readTransientState(model, service);

        // Apply the state
        self.currently_applying_editor_config = true;
        defer self.currently_applying_editor_config = false;
        self.applyWordWrapState(transient_state);
    }

    fn applyWordWrapState(self: *ToggleWordWrapController, state: ?IWordWrapTransientState) void {
        const override2: editor_options.WordWrapOverride = if (state) |s| switch (s.word_wrap_override) {
            .on => .on,
            .off => .off,
        } else .inherit;
        self.editor.setWordWrapOverride2(override2);
    }
};

/// Port of `DiffToggleWordWrapController`.
pub const DiffToggleWordWrapController = struct {
    pub const ID = "diffeditor.contrib.toggleWordWrapController";

    allocator: Allocator,
    diff_editor: IDiffEditor,
    code_editor_service: ICodeEditorService,
    model_listener: ?event.SignalSubscription = null,

    pub const registration: extensions.DiffEditorContributionRegistration = .{
        .id = ID,
        .create = create,
    };

    fn create(allocator: Allocator, diff_editor: IDiffEditor, accessor: ServicesAccessor) !?extensions.DiffEditorContribution {
        const code_editor_service = (try accessor.get(code_editor_service_mod.code_editor_service_id)).*;
        const self = try allocator.create(DiffToggleWordWrapController);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .diff_editor = diff_editor,
            .code_editor_service = code_editor_service,
        };
        if (diff_editor.on_did_change_model) |emitter| {
            self.model_listener = try emitter.listenDisposable(self, onDidChangeModel);
        }
        errdefer if (self.model_listener) |listener| listener.dispose();
        try self.ensureSyncedWordWrapToggle();
        return .{ .id = ID, .context = self, .dispose_fn = dispose };
    }

    fn dispose(context: *anyopaque) void {
        const self: *DiffToggleWordWrapController = @ptrCast(@alignCast(context));
        if (self.model_listener) |listener| listener.dispose();
        self.allocator.destroy(self);
    }

    fn onDidChangeModel(_: void, self: *DiffToggleWordWrapController) !void {
        try self.ensureSyncedWordWrapToggle();
    }

    fn ensureSyncedWordWrapToggle(self: *DiffToggleWordWrapController) !void {
        const original_editor = self.diff_editor.getOriginalEditor() orelse return;
        const modified_editor = self.diff_editor.getModifiedEditor() orelse return;
        const original_model = original_editor.getModel() orelse return;
        const modified_model = modified_editor.getModel() orelse return;

        const original_transient_state = readTransientState(original_model, self.code_editor_service);
        const modified_transient_state = readTransientState(modified_model, self.code_editor_service);

        if (original_transient_state != null and modified_transient_state == null and canToggleWordWrap(self.code_editor_service, original_editor)) {
            try writeTransientState(modified_model, original_transient_state, self.code_editor_service);
            try self.diff_editor.refreshWordWrapLayout();
        }
        if (original_transient_state == null and modified_transient_state != null and canToggleWordWrap(self.code_editor_service, modified_editor)) {
            try writeTransientState(original_model, modified_transient_state, self.code_editor_service);
            try self.diff_editor.refreshWordWrapLayout();
        }
    }
};

/// Port of `EditorWordWrapContextKeyTracker`.
pub const EditorWordWrapContextKeyTracker = struct {
    pub const ID = "workbench.contrib.editorWordWrapContextKeyTracker";

    pub fn createContribution(accessor: ServicesAccessor, a: *Allocator) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const self = try a.create(EditorWordWrapContextKeyTracker);
        self.* = .{ .allocator = a.* };
        errdefer self.destroy();
        try self.start((try accessor.get(editor_service_mod.editor_service_id)).*, (try accessor.get(code_editor_service_mod.code_editor_service_id)).*, (try accessor.get(contextkey.context_key_service_id)).*);
        return .from(EditorWordWrapContextKeyTracker, self, destroy);
    }

    fn destroy(self: *EditorWordWrapContextKeyTracker) void {
        self.deinit();
        self.allocator.destroy(self);
    }

    allocator: Allocator = undefined,
    editor_service: IEditorService = undefined,
    code_editor_service: ICodeEditorService = undefined,
    can_toggle_word_wrap: ?contextkey.IContextKey = null,
    editor_word_wrap: ?contextkey.IContextKey = null,
    is_word_wrap_minified: ?contextkey.IContextKey = null,
    is_dominated_by_long_lines: ?contextkey.IContextKey = null,
    active_editor: ?ICodeEditor = null,
    active_pane_listener: ?event.SignalSubscription = null,
    active_editor_change_listener: ?event.SignalSubscription = null,
    editor_model_listener: ?event.SignalSubscription = null,
    editor_config_listener: ?event.SignalSubscription = null,
    editor_dispose_listener: ?event.SignalSubscription = null,
    started: bool = false,

    pub fn start(self: *EditorWordWrapContextKeyTracker, editor_service: IEditorService, code_editor_service: ICodeEditorService, context_service: contextkey.IContextKeyService) !void {
        if (self.started) return;
        errdefer self.deinit();
        self.editor_service = editor_service;
        self.code_editor_service = code_editor_service;
        self.can_toggle_word_wrap = try context_service.createKey(can_toggle_word_wrap_key, .{ .boolean = false });
        self.editor_word_wrap = try context_service.createKey(editor_word_wrap_key, .{ .boolean = false });
        self.is_word_wrap_minified = try context_service.createKey(is_word_wrap_minified_key, .{ .boolean = false });
        self.is_dominated_by_long_lines = try context_service.createKey(is_dominated_by_long_lines_key, .{ .boolean = false });
        self.active_editor_change_listener = try editor_service.on_did_active_editor_change.listenSignal(self, onDidActiveEditorChange);
        self.started = true;
        try self.onDidActiveEditorChange();
    }

    pub fn deinit(self: *EditorWordWrapContextKeyTracker) void {
        self.detachActiveEditor();
        if (self.active_editor_change_listener) |listener| listener.dispose();
        self.active_editor_change_listener = null;
        if (self.active_pane_listener) |listener| listener.dispose();
        self.active_pane_listener = null;
        inline for (.{ "can_toggle_word_wrap", "editor_word_wrap", "is_word_wrap_minified", "is_dominated_by_long_lines" }) |name| {
            if (@field(self, name)) |key| key.dispose();
            @field(self, name) = null;
        }
        self.started = false;
    }

    pub fn detachEditor(self: *EditorWordWrapContextKeyTracker, editor: *Editor) void {
        if (self.active_editor != editor) return;
        self.detachActiveEditor();
        self.setValues(false, false, false, false);
    }

    fn detachActiveEditor(self: *EditorWordWrapContextKeyTracker) void {
        // Clear each field before disposing it: disposing the editor-dispose
        // listener can synchronously re-enter through detachEditor, and a
        // second dispose of the same subscription faults on Windows.
        const model_listener = self.editor_model_listener;
        self.editor_model_listener = null;
        const config_listener = self.editor_config_listener;
        self.editor_config_listener = null;
        const dispose_listener = self.editor_dispose_listener;
        self.editor_dispose_listener = null;
        self.active_editor = null;
        if (model_listener) |listener| listener.dispose();
        if (config_listener) |listener| listener.dispose();
        if (dispose_listener) |listener| listener.dispose();
    }

    fn onDidActiveEditorChange(self: *EditorWordWrapContextKeyTracker) !void {
        if (self.active_pane_listener) |listener| listener.dispose();
        self.active_pane_listener = null;
        if (self.editor_service.activeEditorPane()) |pane| if (pane.on_did_change_control) |control| {
            self.active_pane_listener = try control.listenSignal(self, onControlChange);
        };
        self.update();
    }

    fn onControlChange(self: *EditorWordWrapContextKeyTracker) !void {
        self.update();
    }

    pub fn update(self: *EditorWordWrapContextKeyTracker) void {
        if (!self.started) return;
        const active_editor = self.code_editor_service.getFocusedCodeEditor() orelse self.code_editor_service.getActiveCodeEditor();
        if (if (active_editor) |active| ICodeEditor.same(self.active_editor, active) else self.active_editor == null) {
            return;
        }
        self.detachActiveEditor();
        self.active_editor = active_editor;

        if (active_editor) |editor| {
            self.editor_model_listener = editor.onDidChangeModel().listenSignal(self, onEditorModelChanged) catch null;
            self.editor_config_listener = editor.onDidChangeConfiguration().listenDisposable(self, onEditorConfigChanged) catch null;
            self.editor_dispose_listener = editor.onWillDispose().listenSignal(self, onEditorDisposed) catch null;
            self.updateFromCodeEditor();
        } else {
            self.setValues(false, false, false, false);
        }
    }

    fn onEditorModelChanged(self: *EditorWordWrapContextKeyTracker) !void {
        self.updateFromCodeEditor();
    }

    fn onEditorConfigChanged(change: editor_options.ConfigurationChangedEvent, self: *EditorWordWrapContextKeyTracker) !void {
        if (change.hasChanged(.wrappingInfo)) {
            self.updateFromCodeEditor();
        }
    }

    fn onEditorDisposed(self: *EditorWordWrapContextKeyTracker) !void {
        self.detachActiveEditor();
        self.setValues(false, false, false, false);
    }

    fn updateFromCodeEditor(self: *EditorWordWrapContextKeyTracker) void {
        const editor = self.active_editor orelse {
            self.setValues(false, false, false, false);
            return;
        };
        const wrapping_info = editor.getWrappingInfo();
        if (!canToggleWordWrap(self.code_editor_service, editor)) {
            self.setValues(false, false, wrapping_info.is_word_wrap_minified, wrapping_info.is_dominated_by_long_lines);
        } else {
            self.setValues(true, wrapping_info.wrapping_column != -1, wrapping_info.is_word_wrap_minified, wrapping_info.is_dominated_by_long_lines);
        }
    }

    fn setValues(self: *EditorWordWrapContextKeyTracker, can_toggle: bool, is_word_wrap: bool, is_minified: bool, dominated: bool) void {
        if (self.can_toggle_word_wrap) |key| key.set(.{ .boolean = can_toggle });
        if (self.editor_word_wrap) |key| key.set(.{ .boolean = is_word_wrap });
        if (self.is_word_wrap_minified) |key| key.set(.{ .boolean = is_minified });
        if (self.is_dominated_by_long_lines) |key| key.set(.{ .boolean = dominated });
    }
};

const is_dominated_expr = contextkey.Expr{ .Defined = is_dominated_by_long_lines_key };
const is_minified_expr = contextkey.Expr{ .Defined = is_word_wrap_minified_key };
const not_minified_expr = contextkey.Expr{ .Not = is_word_wrap_minified_key };
const not_in_diff_expr = contextkey.Expr{ .Not = "inDiffEditor" };
const unwrap_minified_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &is_dominated_expr, &is_minified_expr }) };
const wrap_minified_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &not_in_diff_expr, &is_dominated_expr, &not_minified_expr }) };
const can_toggle_word_wrap_expr = contextkey.Expr{ .Defined = can_toggle_word_wrap_key };
const editor_word_wrap_expr = contextkey.Expr{ .Defined = editor_word_wrap_key };

/// Port of the `EditorTitle` and `MenubarViewMenu` registrations in
/// `src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.ts`.
pub fn registerMenus(menus: *actions.MenuRegistry) !void {
    try menus.appendMenuItem(actions.menu_ids.EditorTitle, .{
        .command = .{
            .id = TOGGLE_WORD_WRAP_ID,
            .title = "Disable wrapping for this file",
            .icon = "word-wrap",
        },
        .group = "navigation",
        .order = 1,
        .when = &unwrap_minified_when,
    });
    try menus.appendMenuItem(actions.menu_ids.EditorTitle, .{
        .command = .{
            .id = TOGGLE_WORD_WRAP_ID,
            .title = "Enable wrapping for this file",
            .icon = "word-wrap",
        },
        .group = "navigation",
        .order = 1,
        .when = &wrap_minified_when,
    });
    try menus.appendMenuItem(actions.menu_ids.MenubarViewMenu, .{
        .command = .{
            .id = TOGGLE_WORD_WRAP_ID,
            .title = "&&Word Wrap",
            .toggled = &editor_word_wrap_expr,
            .precondition = &can_toggle_word_wrap_expr,
        },
        .group = "6_editor",
        .order = 1,
    });
}
