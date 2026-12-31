pub const editorInterface = @import("../../../editor/browser/widget/codeEditor/codeEditorTextEditorAdapter.zig").editorInterface;

fn editorFrom(context: *anyopaque) *Editor {
    return @ptrCast(@alignCast(context));
}

fn textControl(tab: *Tab) ?*Editor {
    // MainThreadDocumentsAndEditors selects the editor with text focus.
    // Either side of an ordinary diff or a Multi Diff can own the key.
    if (tab.activeDiffWidget()) |diff| return diff.focusedEditor();
    return tab.codeEditorControl();
}

fn tabDispatchEditorKey(context: *anyopaque, event: *const KeyInputEvent, fallback: ?KeyInputEvent) void {
    const tab: *Tab = @ptrCast(@alignCast(context));
    var key = event.*;
    const editor = textControl(tab) orelse return;
    // Modal extensions already ran during the DOM keydown/type phase. Mark
    // `in_default_action` so `handleEditorKey` applies the editor's own
    // editing/contribution action without re-entering window keybindings.
    key.in_default_action = true;
    editor.beginModalKeyDispatch();
    defer editor.endModalKeyDispatch();
    tab.handleEditorKey(&key, time_compat.milliTimestamp(editor.clockIo()), fallback) catch |err| {
        editor.setMessage("edit failed: {s}", .{@errorName(err)});
    };
}

fn tabSuggestionsOpen(context: *anyopaque) bool {
    const tab: *Tab = @ptrCast(@alignCast(context));
    const suggest = (textControl(tab) orelse return false).getInstantiatedContribution(@import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController) orelse return false;
    return suggest.isOpen();
}

fn tabCancelEditorSuggestions(context: *anyopaque) void {
    const tab: *Tab = @ptrCast(@alignCast(context));
    const suggest = (textControl(tab) orelse return).getInstantiatedContribution(@import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController) orelse return;
    suggest.cancelSnippetSession();
    suggest.cancel();
}

// Host implementation for compiled-in extensions.
//
// The host owns the generic key-input registry and the built-in extension
// registry. It adapts workbench/editor services to the interfaces in
// `api/common/extensionApi.zig`; extensions see only those interfaces.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

const Editor = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorService = @import("../../services/editor/browser/editorService.zig").EditorService;
const EditorOpening = @import("../../services/editor/browser/editorService.zig").EditorOpening;
const HistoryService = @import("../../services/history/browser/historyService.zig").HistoryService;
const CommandRegistry = @import("../../browser/commands.zig").CommandRegistry;
const QuickInputService = @import("../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const IConfigurationService = @import("../../../platform/configuration/common/configuration.zig").IConfigurationService;
const LanguageFeaturesService = @import("../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const TerminalInstance = @import("../../contrib/terminal/browser/terminalInstance.zig").TerminalInstance;
const TerminalWindowController = @import("../../contrib/terminal/browser/terminalWindowController.zig").Controller;
const EditorInput = @import("../../common/editor/editorInput.zig").EditorInput;
const Tab = @import("../../browser/parts/editor/editorPane.zig").Tab;
const time_compat = @import("../../../base/common/timeCompat.zig");
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const Selection = @import("../../../editor/common/core/selection.zig").Selection;
const TextModel = @import("../../../editor/common/model/textModel.zig").TextModel;
const commands = @import("../../../platform/commands/common/commands.zig");
const ui = @import("ui");
const statusbar_part = @import("../../browser/parts/statusbar/statusbarPart.zig");
const KeyInputEvent = extension_api.KeyInputEvent;
const tunnel = @import("../../../platform/tunnel/common/tunnel.zig");
const TunnelProvider = @import("../../../../extensions/tunnel-forwarding/portForwarding.zig").TunnelProvider;
const extension_api = @import("../common/extensionApi.zig");
const builtin_extension = @import("../common/builtinExtension.zig");
const theme_colors = @import("../../browser/themeColors.zig");
const IClipboardService = @import("../../../platform/clipboard/common/clipboardService.zig").IClipboardService;

const ITextEditor = extension_api.ITextEditor;
const IStatusEntry = extension_api.IStatusEntry;
const IExtensionContext = extension_api.IExtensionContext;

/// The compiled extension host consumes the same editor, command and status
/// services as the extension-host actors.
pub const Services = struct {
    io: std.Io,
    layout: ?*const @import("../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService = null,
    palette: ?*const ?*theme_colors.ThemeColors = null,
    color_changes: ?*theme_colors.ColorChanges = null,
    window: ?*@import("../../../base/common/windowDispatch.zig").Queue = null,
    editors: EditorService,
    editor_opening: *EditorOpening,
    history: *HistoryService,
    terminal_controller: *TerminalWindowController,
    scm_service: ?*const ?*@import("../../contrib/scm/common/scm.zig").ISCMService = null,
    commands: *CommandRegistry,
    statusbar: *statusbar_part.StatusbarService,
    editor_status: *@import("../../browser/parts/editor/editorStatus.zig").EditorStatus,
    quick_input: *QuickInputService,
    language_features: *const ?*LanguageFeaturesService,
    configuration: IConfigurationService,
    group_actions: *@import("../../browser/parts/editor/editorActions.zig").GroupActions,
    clipboard: IClipboardService,
    keybindings: ?extension_api.IKeybindingService = null,
};

pub const BuiltinExtensionHost = struct {
    const Subscription = @import("../../../base/common/event.zig").SignalSubscription;

    allocator: Allocator,
    services: Services,
    reset_handlers: std.ArrayList(extension_api.StatusEntryKeyHandler) = .empty,
    key_editor_change: ?extension_api.IDisposable = null,
    key_mouse: ?Subscription = null,
    key_editor_dispose: ?Subscription = null,
    extensions: builtin_extension.BuiltinExtensionRegistry,
    context: IExtensionContext,
    tunnel_service: tunnel.TunnelService = .{},
    tunnel_provider: TunnelProvider = undefined,
    cursor_override_editor: ?*Editor = null,
    cursor_override_dispose_listener: ?usize = null,
    cursor_value: ?extension_api.CursorOverride = null,
    cursor_colors_value: ?extension_api.TextEditorCursorColors = null,

    pub fn init(allocator: Allocator, services: Services) !*BuiltinExtensionHost {
        const self = try allocator.create(BuiltinExtensionHost);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .services = services,
            .extensions = builtin_extension.BuiltinExtensionRegistry.init(allocator),
            .context = undefined,
        };
        self.extensions.setErrorCallback(.{ .context = self, .report = reportActivationError });
        self.context = .{
            .allocator = allocator,
            .disposables = undefined,
            .commands = .{
                .context = self,
                .register_fn = registerCommand,
                .execute_fn = executeCommand,
                .execute_with_argument_fn = executeCommandWithArgument,
                .execute_with_completion_fn = executeCommandWithCompletion,
                .locations_fn = executeLocationProvider,
                .request_locations_fn = requestLocationProvider,
            },
            .context_keys = services.commands.context_keys,
            .keybindings = services.keybindings,
            .editors = .{
                .context = self,
                .active_text_editor_fn = activeTextEditor,
                .register_selection_formatter_fn = registerSelectionFormatter,
                .on_did_change_active_editor_fn = onDidChangeActiveEditor,
                .set_active_cursor_fn = setActiveCursor,
                .set_active_cursor_colors_fn = setActiveCursorColors,
            },
            .window = .{
                .terminals = .{ .context = self, .create = createExtensionTerminal, .running = extensionTerminalRunning, .send_text = sendTerminalText },
                .context = self,
                .create_status_entry_fn = createStatusEntry,
                .show_overlay_fn = showOverlay,
                .set_message_fn = setWindowMessage,
                .force_close_active_fn = forceCloseActive,
                .close_active_group_fn = closeActiveGroup,
                .force_close_active_group_fn = forceCloseActiveGroup,
                .open_path_fn = openPath,
                .switch_tab_fn = switchTab,
                .io = services.io,
                .working_directory_fn = workingDirectory,
                .show_quick_pick_fn = showQuickPick,
                .hide_quick_pick_fn = hideQuickPick,
                .has_active_group_fn = hasActiveGroup,
                .has_active_buffer_fn = hasActiveBuffer,
                .active_buffer_path_fn = activeBufferPath,
                .transpose_active_group_fn = transposeActiveGroup,
                .goto_last_accessed_buffer_fn = gotoLastAccessedBuffer,
                .goto_last_modified_buffer_fn = gotoLastModifiedBuffer,
                .list_open_buffers_fn = listOpenBuffers,
                .activate_open_buffer_fn = activateOpenBuffer,
                .active_diagnostics_fn = activeDiagnostics,
            },
            .workspace = .{
                .update_user_configuration_fn = updateUserConfiguration,
                .register_tunnel_provider = registerTunnelProvider,
                .context = self,
                .text_document_fn = getTextDocument,
                .changed_files_fn = changedFiles,
                .list_files_fn = listFiles,
                .get_bool_fn = getBool,
                .get_string_fn = getString,
            },
            .history = .{
                .context = self,
                .go_back_fn = historyGoBack,
                .go_forward_fn = historyGoForward,
                .record_navigation_fn = historyRecord,
                .list_navigation_entries_fn = listNavigationEntries,
                .restore_navigation_entry_fn = restoreNavigationEntry,
            },
            .clipboard = services.clipboard,
        };
        self.key_editor_change = try onDidChangeActiveEditor(self, .{ .context = self, .callback = onKeyEditorChanged });
        errdefer if (self.key_editor_change) |listener| listener.dispose();
        try self.bindKeyEditor(self.activeEditorInterface());
        try self.tunnel_provider.activate(&self.context);
        return self;
    }

    /// Registers and activates a single built-in extension on this host. If
    /// activation fails, the entry is removed after rollback so the caller can
    /// handle the error cleanly.
    pub fn registerAndActivateBuiltin(self: *BuiltinExtensionHost, extension: builtin_extension.IBuiltinExtension) !void {
        try self.extensions.register(extension);
        self.extensions.activateExtension(extension.id, self.context) catch |err| {
            _ = self.extensions.unregister(extension.id);
            return err;
        };
    }

    /// Deactivates and removes a single built-in extension by ID.
    pub fn unregisterBuiltin(self: *BuiltinExtensionHost, id: []const u8) bool {
        return self.extensions.unregister(id);
    }

    pub fn hasKeyHandlers(self: *const BuiltinExtensionHost) bool {
        return self.services.commands.platform.hasStackedOverride("type") or self.reset_handlers.items.len > 0;
    }

    pub fn deinit(self: *BuiltinExtensionHost) void {
        self.tunnel_provider.deinit();
        self.extensions.deinit();
        self.clearCursorOverride();
        if (self.key_editor_change) |listener| listener.dispose();
        self.clearKeyEditor();
        self.reset_handlers.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn registerBuiltin(self: *BuiltinExtensionHost, extension: builtin_extension.IBuiltinExtension) !void {
        try self.extensions.register(extension);
    }

    pub fn activate(self: *BuiltinExtensionHost) void {
        self.extensions.activateAll(self.context);
    }

    pub fn dispatchKey(self: *BuiltinExtensionHost, event: *const KeyInputEvent) bool {
        if (!self.hasKeyHandlers()) return false;
        if (event.from_paste or event.key == .paste_start or event.key == .paste_end) return false;
        const win = self.services.statusbar.main_part.ui_window orelse return false;
        var key = event.*;
        if (win.document().focusedElement() == null) {
            if (self.services.editors.activeEditorPane()) |pane| {
                pane.focusEditor();
            }
        }
        return ui.event.dispatchEventInFocusScope(win.document(), &key, null);
    }

    fn clearKeyEditor(self: *BuiltinExtensionHost) void {
        if (self.key_mouse) |listener| listener.dispose();
        if (self.key_editor_dispose) |listener| listener.dispose();
        self.key_mouse = null;
        self.key_editor_dispose = null;
    }

    fn onKeyEditorDisposed(self: *BuiltinExtensionHost) !void {
        self.clearKeyEditor();
    }

    fn onKeyEditorChanged(context: *anyopaque, active: ?ITextEditor) void {
        const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
        self.bindKeyEditor(active) catch |err| self.setActiveMessage("editor input listener failed: {s}", .{@errorName(err)});
    }

    fn bindKeyEditor(self: *BuiltinExtensionHost, active: ?ITextEditor) !void {
        self.clearKeyEditor();
        const editor = editorFrom((active orelse return).context);
        self.key_editor_dispose = try editor.on_will_dispose.listenSignal(self, onKeyEditorDisposed);
        errdefer self.clearKeyEditor();
        self.key_mouse = try editor.on_did_mouse_event.listenDisposable(self, onEditorMouse);
    }

    fn onEditorMouse(event: @import("../../../editor/browser/editorBrowser.zig").EditorMouseEvent, self: *BuiltinExtensionHost) !void {
        if (event.event.kind != .down) return;
        self.resetKeyInput();
    }

    pub fn resetKeyInput(self: *BuiltinExtensionHost) void {
        for (self.reset_handlers.items) |handler| {
            if (handler.reset) |reset| reset(handler.context);
        }
    }

    fn removeResetHandler(self: *BuiltinExtensionHost, context: *anyopaque) void {
        for (self.reset_handlers.items, 0..) |handler, index| {
            if (handler.context == context) {
                _ = self.reset_handlers.swapRemove(index);
                return;
            }
        }
    }

    fn reportKeyError(context: *anyopaque, err: anyerror) void {
        const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
        self.setActiveMessage("key handler failed: {s}", .{@errorName(err)});
    }

    fn reportActivationError(context: *anyopaque, id: []const u8, err: anyerror) void {
        const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
        std.log.warn("built-in extension {s} failed to activate: {s}", .{ id, @errorName(err) });
        self.setActiveMessage("extension {s} failed: {s}", .{ id, @errorName(err) });
    }

    fn setActiveMessage(self: *BuiltinExtensionHost, comptime fmt: []const u8, args: anytype) void {
        if (self.services.editors.activeEditorPane()) |tab| if (textControl(tab)) |editor| editor.setMessage(fmt, args);
    }

    fn clearCursorOverride(self: *BuiltinExtensionHost) void {
        const editor = self.cursor_override_editor orelse return;
        editor.on_will_dispose.unlisten(self.cursor_override_dispose_listener.?);
        self.cursor_override_editor = null;
        self.cursor_override_dispose_listener = null;
        editor.setCursorOverride(self, null);
        editor.setCursorColorsOverride(self, null);
    }

    fn onCursorStyleEditorDispose(_: void, self: *BuiltinExtensionHost) !void {
        // The editor is being destroyed, so no option update is needed.
        self.cursor_override_editor = null;
        self.cursor_override_dispose_listener = null;
        self.cursor_value = null;
        self.cursor_colors_value = null;
    }

    fn activeControlIdentity(self: *BuiltinExtensionHost, editor: ?ITextEditor) ?*anyopaque {
        if (editor) |value| return value.context;
        const tab = self.services.editors.activeEditorPane() orelse return null;
        return tab.interface().getControl();
    }

    fn activeEditorInterface(self: *BuiltinExtensionHost) ?ITextEditor {
        const tab = self.services.editors.activeEditorPane() orelse return null;
        var editor = editorInterface(textControl(tab) orelse return null);
        editor.modified_ranges_fn = modifiedRanges;
        if (tab.isDiff() or tab.isMultiDiff()) editor.diff_navigation = .{
            .context = tab,
            .multi = tab.isMultiDiff(),
            .reveal_boundary = revealDiffBoundary,
            .is_active = isActiveDiffEditor,
        };
        editor.keyboard_input = .{
            .context = tab,
            .dispatch = tabDispatchEditorKey,
            .cancel_suggestions = tabCancelEditorSuggestions,
            .suggestions_open = tabSuggestionsOpen,
        };
        return editor;
    }
};

fn isActiveDiffEditor(context: *anyopaque, source: *const ITextEditor) bool {
    const tab: *Tab = @ptrCast(@alignCast(context));
    // Virtualized templates can rebind the same editor to another file.
    const current = textControl(tab) orelse return false;
    return current == editorFrom(source.context) and current.model == source.model;
}

fn revealDiffBoundary(context: *anyopaque, last: bool) !void {
    const tab: *Tab = @ptrCast(@alignCast(context));
    if (tab.multi_diff) |multi| return multi.widget.goToChangeBoundary(last);
    if (tab.diff) |diff| try diff.widget.revealDiffBoundary(last);
}

const LineRange = @import("../../../editor/common/core/ranges/lineRange.zig").LineRange;

/// Adapt Quick Diff's modified line ranges while the controller owns the
/// model. Empty ranges retain the exact deletion point, including EOF.
fn modifiedRanges(context: *anyopaque, allocator: Allocator) !?[]LineRange {
    const Controller = @import("../../contrib/scm/browser/quickDiffWidget.zig").QuickDiffEditorController;
    const controller = editorFrom(context).getInstantiatedContribution(Controller) orelse return null;
    if (controller.reference == null) return null;
    const model = controller.model;
    var result: std.ArrayList(LineRange) = .empty;
    errdefer result.deinit(allocator);
    for (model.changes.items) |change| {
        if (!model.service.isQuickDiffProviderVisible(change.provider_id)) continue;
        try result.append(allocator, change.change2.modified);
    }
    return try result.toOwnedSlice(allocator);
}

fn activeTextEditor(context: *anyopaque) ?ITextEditor {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.activeEditorInterface();
}

fn setActiveCursor(context: *anyopaque, cursor: ?extension_api.CursorOverride) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    self.cursor_value = cursor;
    try syncCursorOverride(self);
}

fn setActiveCursorColors(context: *anyopaque, colors: ?extension_api.TextEditorCursorColors) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    self.cursor_colors_value = colors;
    try syncCursorOverride(self);
}

fn syncCursorOverride(self: *BuiltinExtensionHost) !void {
    const active = if (self.cursor_value != null or self.cursor_colors_value != null)
        if (self.services.editors.activeEditorPane()) |tab| textControl(tab) else null
    else
        null;
    if (self.cursor_override_editor != active) {
        self.clearCursorOverride();
        if (active) |editor| {
            self.cursor_override_dispose_listener = try editor.on_will_dispose.listen(self, BuiltinExtensionHost.onCursorStyleEditorDispose);
            self.cursor_override_editor = editor;
        }
    }
    if (active) |editor| {
        editor.setCursorOverride(self, self.cursor_value);
        editor.setCursorColorsOverride(self, self.cursor_colors_value);
    }
}

const ActiveEditorRegistration = struct {
    host: *BuiltinExtensionHost,
    listener: extension_api.EditorChangeListener,
    last_editor: ?*anyopaque,
    active_id: usize = undefined,
    visible_id: usize = undefined,

    fn dispose(self: *ActiveEditorRegistration) void {
        const service = self.host.services.editors;
        service.onDidActiveEditorChange().unlisten(self.active_id);
        service.onDidVisibleEditorsChange().unlisten(self.visible_id);
        self.host.allocator.destroy(self);
    }

    fn onActive(_: ?*EditorInput, self: *ActiveEditorRegistration) !void {
        self.notify();
    }
    fn onVisible(_: void, self: *ActiveEditorRegistration) !void {
        self.notify();
    }
    fn notify(self: *ActiveEditorRegistration) void {
        const editor = self.host.activeEditorInterface();
        // Non-text inputs also own modal prompts. Switching between two
        // previews must notify the owner even though both lack a code editor.
        const context = self.host.activeControlIdentity(editor);
        if (self.last_editor == context) return;
        self.last_editor = context;
        self.listener.callback(self.listener.context, editor);
    }
};

fn onDidChangeActiveEditor(context: *anyopaque, listener: extension_api.EditorChangeListener) anyerror!extension_api.IDisposable {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const registration = try self.allocator.create(ActiveEditorRegistration);
    errdefer self.allocator.destroy(registration);
    registration.* = .{
        .host = self,
        .listener = listener,
        .last_editor = self.activeControlIdentity(self.activeEditorInterface()),
    };
    const service = self.services.editors;
    registration.active_id = try service.onDidActiveEditorChange().listen(registration, ActiveEditorRegistration.onActive);
    errdefer service.onDidActiveEditorChange().unlisten(registration.active_id);
    registration.visible_id = try service.onDidVisibleEditorsChange().listen(registration, ActiveEditorRegistration.onVisible);
    return extension_api.IDisposable.from(ActiveEditorRegistration, registration, ActiveEditorRegistration.dispose);
}

const CommandState = struct {
    host: *BuiltinExtensionHost,
    id: []u8,
    label: []u8,
    handler: extension_api.CommandHandler,
};

fn runRegisteredCommand(context: *anyopaque) anyerror!void {
    const state: *CommandState = @ptrCast(@alignCast(context));
    return state.handler.run(state.handler.context);
}

fn runRegisteredCommandWithArgument(context: *anyopaque, argument: commands.CommandArgument) anyerror!void {
    const state: *CommandState = @ptrCast(@alignCast(context));
    if (state.handler.run_with_argument) |run| return run(state.handler.context, argument);
    return state.handler.run(state.handler.context);
}

const CommandRegistration = struct {
    host: *BuiltinExtensionHost,
    state: *CommandState,
    stacked: ?commands.CommandRegistry.Registration = null,

    fn dispose(context: *anyopaque) void {
        const self: *CommandRegistration = @ptrCast(@alignCast(context));
        if (self.stacked) |*reg| {
            reg.dispose();
        } else {
            self.host.services.commands.unregister(self.state.id);
        }
        self.host.allocator.free(self.state.id);
        self.host.allocator.free(self.state.label);
        self.host.allocator.destroy(self.state);
        self.host.allocator.destroy(self);
    }
};

fn registerCommand(
    context: *anyopaque,
    id: []const u8,
    label: []const u8,
    handler: extension_api.CommandHandler,
) anyerror!extension_api.IDisposable {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const state = try self.allocator.create(CommandState);
    errdefer self.allocator.destroy(state);
    const id_copy = try self.allocator.dupe(u8, id);
    errdefer self.allocator.free(id_copy);
    const label_copy = try self.allocator.dupe(u8, label);
    errdefer self.allocator.free(label_copy);
    state.* = .{ .host = self, .id = id_copy, .label = label_copy, .handler = handler };
    const registration = try self.allocator.create(CommandRegistration);
    errdefer self.allocator.destroy(registration);
    const cmd = commands.Command{
        .id = state.id,
        .context = state,
        .run = runRegisteredCommand,
        .run_with_argument = if (handler.run_with_argument != null) runRegisteredCommandWithArgument else null,
    };
    if (!handler.show_in_palette) {
        const stacked = try self.services.commands.platform.registerStacked(cmd);
        registration.* = .{ .host = self, .state = state, .stacked = stacked };
    } else {
        try self.services.commands.registerCommand(cmd, .{ .id = state.id, .title = state.label, .category = handler.category }, .{});
        registration.* = .{ .host = self, .state = state };
    }
    return .{ .context = registration, .disposeFn = CommandRegistration.dispose };
}

fn executeCommand(context: *anyopaque, id: []const u8) anyerror!bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.commands.platform.execute(id);
}

fn executeCommandWithArgument(context: *anyopaque, id: []const u8, argument: commands.CommandArgument) anyerror!bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.commands.platform.executeWithArgument(id, argument);
}

/// Built-in API command IDs map to the model-and-position commands in goToSymbol.ts.
fn executeLocationProvider(context: *anyopaque, arena: Allocator, id: []const u8, model: *TextModel, position: Position) ![]const extension_api.LocationLink {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const features = self.services.language_features.* orelse return &.{};
    return collectLocationLinks(features, arena, id, model, position, .None);
}

fn collectLocationLinks(features: *LanguageFeaturesService, arena: Allocator, id: []const u8, model: *TextModel, position: Position, token: @import("../../../base/common/cancellation.zig").CancellationToken) ![]const extension_api.LocationLink {
    const symbols = @import("../../../editor/contrib/gotoSymbol/browser/goToSymbol.zig");
    const links = if (std.mem.eql(u8, id, "vscode.executeReferenceProvider"))
        try symbols.getReferencesAtPosition(arena, &features.reference_provider, model, position, false, false, token)
    else if (std.mem.eql(u8, id, "vscode.executeImplementationProvider"))
        try symbols.getImplementationsAtPosition(arena, &features.implementation_provider, model, position, false, token)
    else
        return error.UnknownCommand;
    var sorted = try @import("../../../editor/contrib/gotoSymbol/browser/referencesModel.zig").ReferencesModel.init(arena, links, "");
    defer sorted.deinit();
    const result = try arena.alloc(extension_api.LocationLink, sorted.references.len);
    for (result, sorted.references) |*link, reference| link.* = reference.link;
    return result;
}

const LocationRequest = struct {
    const Window = @import("../../../base/common/windowDispatch.zig");
    const Source = @import("../../../base/common/cancellation.zig").CancellationTokenSource;
    const Emitter = @import("../../../base/common/event.zig").Emitter(usize);
    allocator: Allocator,
    arena: Allocator,
    window: *Window.Queue,
    document: *@import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument,
    features: *LanguageFeaturesService,
    command: []const u8,
    position: Position,
    callback: extension_api.LocationProviderCallback,
    registry: *Emitter,
    registry_listener: Emitter.ListenerId,
    content_listener: ?usize = null,
    source: Source,
    future: std.Io.Future(anyerror![]const extension_api.LocationLink),
    completion: Window.Task,

    fn run(self: *LocationRequest) anyerror![]const extension_api.LocationLink {
        defer self.completion.post();
        const token = try self.source.token();
        try token.throwIfCancellationRequested();
        const links = try collectLocationLinks(self.features, self.arena, self.command, self.document.model, self.position, token);
        try token.throwIfCancellationRequested();
        return links;
    }

    fn changed(_: usize, self: *LocationRequest) !void {
        self.source.cancel();
    }

    fn contentChanged(_: @import("../../../editor/common/textModelEvents.zig").InternalModelContentChangeEvent, self: *LocationRequest) !void {
        self.source.cancel();
    }

    fn dispose(self: *LocationRequest) void {
        self.registry.unlisten(self.registry_listener);
        if (self.content_listener) |listener| self.document.model.removeDidChangeContentListener(listener);
        self.source.deinit();
        self.document.release();
        self.completion.schedule(null);
        self.allocator.destroy(self);
    }

    fn cancel(context: *anyopaque) void {
        const self: *LocationRequest = @ptrCast(@alignCast(context));
        self.completion.detach();
        self.source.cancel();
        _ = self.future.cancel(self.window.io) catch &.{};
        self.dispose();
    }

    fn complete(context: *anyopaque, _: i64, _: bool) bool {
        const self: *LocationRequest = @ptrCast(@alignCast(context));
        const value = self.future.await(self.window.io);
        const token = self.source.token() catch @import("../../../base/common/cancellation.zig").CancellationToken.Cancelled;
        const result: anyerror![]const extension_api.LocationLink = if (token.isCancellationRequested()) error.CancellationError else value;
        const callback = self.callback;
        self.dispose();
        callback.complete(callback.context, result);
        return true;
    }
};

fn requestLocationProvider(context: *anyopaque, arena: Allocator, id: []const u8, model: *TextModel, position: Position, callback: extension_api.LocationProviderCallback) !?extension_api.IDisposable {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const features = self.services.language_features.* orelse {
        callback.complete(callback.context, &.{});
        return null;
    };
    const registry = if (std.mem.eql(u8, id, "vscode.executeReferenceProvider"))
        &features.reference_provider.on_did_change
    else if (std.mem.eql(u8, id, "vscode.executeImplementationProvider"))
        &features.implementation_provider.on_did_change
    else
        return error.UnknownCommand;
    const window = self.services.window orelse {
        callback.complete(callback.context, executeLocationProvider(context, arena, id, model, position));
        return null;
    };
    const editor_interface = self.activeEditorInterface() orelse return error.NoActiveEditor;
    if (editor_interface.model != model) return error.NoActiveEditor;
    const editor = editorFrom(editor_interface.context);
    if (window.scheduler == null) {
        callback.complete(callback.context, executeLocationProvider(context, arena, id, model, position));
        return null;
    }
    // Keep the immediate path for local, synchronous providers. Only host
    // providers require an asynchronous window-fiber boundary.
    const needs_fiber = if (std.mem.eql(u8, id, "vscode.executeReferenceProvider")) blk: {
        const providers = try features.reference_provider.ordered(arena, model, false);
        defer arena.free(providers);
        for (providers) |provider| if (provider.requires_window_fiber) break :blk true;
        break :blk false;
    } else blk: {
        const providers = try features.implementation_provider.ordered(arena, model, false);
        defer arena.free(providers);
        for (providers) |provider| if (provider.requires_window_fiber) break :blk true;
        break :blk false;
    };
    if (!needs_fiber) {
        callback.complete(callback.context, executeLocationProvider(context, arena, id, model, position));
        return null;
    }

    const request = try self.allocator.create(LocationRequest);
    errdefer self.allocator.destroy(request);
    var source = try LocationRequest.Source.init(self.allocator);
    errdefer source.deinit();
    editor.document.retain();
    errdefer editor.document.release();
    request.* = .{
        .allocator = self.allocator,
        .arena = arena,
        .window = window,
        .document = editor.document,
        .features = features,
        .command = if (std.mem.eql(u8, id, "vscode.executeReferenceProvider")) "vscode.executeReferenceProvider" else "vscode.executeImplementationProvider",
        .position = position,
        .callback = callback,
        .registry = registry,
        .registry_listener = undefined,
        .source = source,
        .future = undefined,
        .completion = .{ .queue = window, .context = request, .run = LocationRequest.complete, .progress = true },
    };
    request.registry_listener = try registry.listen(request, LocationRequest.changed);
    errdefer registry.unlisten(request.registry_listener);
    request.content_listener = try model.onDidChangeContentWithContextId(request, LocationRequest.contentChanged);
    errdefer model.removeDidChangeContentListener(request.content_listener.?);
    request.future = try window.io.concurrent(LocationRequest.run, .{request});
    return .{ .context = request, .disposeFn = LocationRequest.cancel };
}

fn registerSelectionFormatter(context: *anyopaque, formatter: extension_api.SelectionFormatter) !extension_api.IDisposable {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.editor_status.registerSelectionFormatter(formatter);
}

const OverlayState = struct {
    host: *BuiltinExtensionHost,
    root: *ui.Node,
    overlay: extension_api.WindowOverlay,
    listener: BuiltinExtensionHost.Subscription,
    color_listener: ?BuiltinExtensionHost.Subscription = null,

    fn onLayout(size: @import("../../../platform/layout/browser/layoutService.zig").Dimension, self: *OverlayState) !void {
        const palette = if (self.host.services.palette) |current| current.* else null;
        try self.layout(size.width, size.height, palette);
    }

    fn onColors(palette: ?*const theme_colors.ThemeColors, self: *OverlayState) !void {
        const doc = self.root.ownerDocument();
        try self.layout(doc.cols, doc.rows, palette);
    }

    fn layout(self: *OverlayState, width: usize, height: usize, palette: ?*const theme_colors.ThemeColors) !void {
        const win = self.root.ownerDocument().defaultView() orelse return;
        try self.overlay.layout(self.root, .{
            .cols = width,
            .rows = height -| self.host.services.layout.?.getSize(.statusbar).height,
            .cell_borders = win.cellBorders(),
            .quick_input_background = theme_colors.quickInputBackground(palette),
        });
        win.requestPresentation();
    }

    fn dispose(context: *anyopaque) void {
        const self: *OverlayState = @ptrCast(@alignCast(context));
        if (self.color_listener) |listener| listener.dispose();
        self.listener.dispose();
        const doc = self.root.ownerDocument();
        self.root.remove();
        if (doc.defaultView()) |win| win.requestPresentation();
        self.host.allocator.destroy(self);
    }
};

fn showOverlay(context: *anyopaque, overlay: extension_api.WindowOverlay) !extension_api.IDisposable {
    const host: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const layout = host.services.layout orelse return .none;
    const container = layout.base.activeContainer() orelse return .none;
    const doc = container.ownerDocument();
    const parent = doc.root orelse return .none;
    const state = try host.allocator.create(OverlayState);
    errdefer host.allocator.destroy(state);
    const root = try doc.createElement(.div);
    errdefer root.remove();
    state.* = .{
        .host = host,
        .root = root,
        .overlay = overlay,
        .listener = try layout.base.on_did_layout_main_container.listenDisposable(state, OverlayState.onLayout),
    };
    errdefer state.listener.dispose();
    if (host.services.color_changes) |changes| {
        state.color_listener = try changes.listenDisposable(state, OverlayState.onColors);
    }
    errdefer if (state.color_listener) |listener| listener.dispose();
    try OverlayState.onLayout(.{ .width = doc.cols, .height = doc.rows }, state);
    _ = try parent.appendChild(root);
    return .{ .context = state, .disposeFn = OverlayState.dispose };
}

const StatusEntryState = struct {
    host: *BuiltinExtensionHost,
    id: []u8,
    name: []u8,
    accessor: statusbar_part.EntryAccessor,
    document: ?*ui.Document,
    options: extension_api.StatusEntryOptions = .{},
    text: [256]u8 = undefined,
    text_len: usize = 0,
    has_reset_handler: bool = false,

    // Minecode's modal extensions lend their status entry a prompt. Listen
    // after Quick Input and before the focused InputBox edits the event.
    fn listeners(self: *StatusEntryState) ui.Listener {
        return .{ .context = self, .capture = true, .key_down = onKeyDown, .mouse_down = onMouseDown };
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *StatusEntryState = @ptrCast(@alignCast(context.?));
        if (event.default_prevented or self.accessor.activeInput() == null) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        if (self.options.key_handler) |handler| {
            _ = handler.handle(handler.context, event) catch |err| BuiltinExtensionHost.reportKeyError(self.host, err);
            return;
        }
        _ = self.host.dispatchKey(event);
    }

    fn onMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *StatusEntryState = @ptrCast(@alignCast(context.?));
        const input = self.accessor.activeInput() orelse return;
        if (input.currentNode()) |node| if (node.contains(event.target)) return;
        if (self.options.key_handler) |handler| {
            if (handler.reset) |reset| reset(handler.context);
        } else {
            self.host.resetKeyInput();
        }
    }

    fn setText(context: *anyopaque, text: []const u8, input: ?*ui.InputBox) void {
        const self: *StatusEntryState = @ptrCast(@alignCast(context));
        self.accessor.part.setInput(self.accessor.handle, input);
        const len = @min(text.len, self.text.len);
        if (std.mem.eql(u8, self.text[0..self.text_len], text[0..len])) return;
        @memcpy(self.text[0..len], text[0..len]);
        self.text_len = len;
        self.accessor.update(.{
            .name = self.name,
            .text = self.text[0..self.text_len],
        });
    }

    fn dispose(context: *anyopaque) void {
        const self: *StatusEntryState = @ptrCast(@alignCast(context));
        if (self.has_reset_handler) self.host.removeResetHandler(self.options.key_handler.?.context);
        if (self.document) |doc| _ = doc.removeEventListener(self.listeners());
        self.accessor.dispose();
        self.host.allocator.free(self.id);
        self.host.allocator.free(self.name);
        self.host.allocator.destroy(self);
    }
};

fn createStatusEntry(context: *anyopaque, id: []const u8, name: []const u8, options: extension_api.StatusEntryOptions) anyerror!IStatusEntry {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const state = try self.allocator.create(StatusEntryState);
    errdefer self.allocator.destroy(state);
    const id_copy = try self.allocator.dupe(u8, id);
    errdefer self.allocator.free(id_copy);
    const name_copy = try self.allocator.dupe(u8, name);
    errdefer self.allocator.free(name_copy);
    const accessor = try self.services.statusbar.addEntry(.{
        .name = name_copy,
        .text = "",
    }, id_copy, options.alignment, .{ .number = options.priority });
    state.* = .{
        .host = self,
        .id = id_copy,
        .name = name_copy,
        .accessor = accessor,
        .document = if (accessor.part.ui_window) |window| window.document() else null,
        .options = options,
    };
    errdefer accessor.dispose();
    if (options.key_handler) |handler| {
        if (handler.reset != null) {
            try self.reset_handlers.append(self.allocator, handler);
            state.has_reset_handler = true;
        }
    }
    if (state.document) |doc| try doc.addEventListener(state.listeners());
    return .{
        .context = state,
        .set_text_fn = StatusEntryState.setText,
        .dispose_fn = StatusEntryState.dispose,
    };
}

fn registerTunnelProvider(context: *anyopaque, provider: tunnel.ITunnelProvider) !extension_api.IDisposable {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.tunnel_service.setTunnelProvider(provider);
}

fn createExtensionTerminal(context: *anyopaque, options: extension_api.TerminalOptions) !usize {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const executable = try @import("../../../platform/terminal/node/terminalProfiles.zig").findTerminalExecutable(self.allocator, self.services.io, options.shell_path) orelse return error.ExecutableNotFound;
    defer self.allocator.free(executable);
    const instance = try self.services.terminal_controller.launchProcess(options.name, executable, options.shell_args, null);
    return instance.id;
}

fn extensionTerminalRunning(context: *anyopaque, id: usize) bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const service = self.services.terminal_controller.service orelse return false;
    const instance = service.getInstanceFromId(id) orelse return false;
    return instance.process_state == .running;
}

fn sendTerminalText(context: *anyopaque, id: usize, text: []const u8) void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const service = self.services.terminal_controller.service orelse return;
    if (service.getInstanceFromId(id)) |instance| instance.writeInput(text);
}

fn updateUserConfiguration(context: *anyopaque, key: []const u8, value: ?std.json.Value) !void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    try self.services.configuration.requestUpdateValue(key, value, .USER);
}

fn setWindowMessage(context: *anyopaque, text: []const u8) void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    if (self.services.editors.activeEditorPane()) |tab| {
        if (textControl(tab)) |editor| {
            editor.setMessage("{s}", .{text});
            return;
        }
    }
    self.services.statusbar.showHint(text);
}

fn forceCloseActive(context: *anyopaque) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    try self.services.group_actions.forceCloseActive();
}

// An empty view has no editor-close completion or unsaved input. Remove
// only this split, or quit when it is the last view.
fn closeEmptyView(self: *BuiltinExtensionHost) !bool {
    const part = self.services.group_actions.part;
    const pane = part.activeView() orelse return false;
    if (pane.group.model.count() != 0) return false;
    if (part.count() > 1) {
        try self.services.group_actions.closeEmptyActiveGroup();
    } else {
        quitIfNoEditors(self);
    }
    return true;
}

fn closeActiveGroup(context: *anyopaque) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    if (try closeEmptyView(self)) return;
    const Request = struct {
        allocator: Allocator,
        host: *BuiltinExtensionHost,

        fn complete(request_context: *anyopaque, success: bool) void {
            const self_request: *@This() = @ptrCast(@alignCast(request_context));
            const host = self_request.host;
            self_request.allocator.destroy(self_request);
            if (success) quitIfNoEditors(host);
        }
    };
    const request = try self.allocator.create(Request);
    request.* = .{ .allocator = self.allocator, .host = self };
    self.services.group_actions.closeEditorsAndGroupWithOptions(.{
        .completion = .{ .context = request, .complete = Request.complete },
    }) catch |err| {
        self.allocator.destroy(request);
        return err;
    };
}

fn executeCommandWithCompletion(context: *anyopaque, id: []const u8, completion: commands.Completion) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const registered = self.services.commands.get(id) orelse return error.CommandNotFound;
    if (registered.run_async) |handler| return handler(registered.context, &.{}, completion);
    try registered.execute();
    completion.finish(completion.context, null);
}

fn forceCloseActiveGroup(context: *anyopaque) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    if (try closeEmptyView(self)) return;
    try self.services.group_actions.forceCloseActiveGroup();
    quitIfNoEditors(self);
}

fn quitIfNoEditors(self: *BuiltinExtensionHost) void {
    if (self.services.editors.tabCount() != 0) return;
    _ = self.services.commands.execute("workbench.action.quit") catch {};
}

fn openPath(context: *anyopaque, path: []const u8) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    try self.services.editor_opening.openPathWithOptions(path, .{});
}

fn workingDirectory(context: *anyopaque) ?[]const u8 {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.history.getLastActiveWorkspaceRoot(null, null);
}

const QuickPickBinding = struct {
    host: *BuiltinExtensionHost,
    options: extension_api.QuickPickOptions,

    fn accept(ctx: *anyopaque, picker: *@import("../../../platform/quickinput/browser/quickInput.zig").QuickPick) !void {
        const self: *QuickPickBinding = @ptrCast(@alignCast(ctx));
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        try self.options.on_accept(self.options.context, item.id, picker.value.items);
    }

    fn cleanup(ctx: *anyopaque) void {
        const self: *QuickPickBinding = @ptrCast(@alignCast(ctx));
        const value = self.host.services.quick_input.pickerRef().value.items;
        const on_cleanup = self.options.on_cleanup;
        const user_ctx = self.options.context;
        self.host.allocator.destroy(self);
        on_cleanup(user_ctx, value);
    }
};

fn showQuickPick(context: *anyopaque, items: []const extension_api.QuickPickItem, options: extension_api.QuickPickOptions) !void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const Item = @import("../../../platform/quickinput/common/quickInput.zig").QuickPickItem;
    const translated = try self.allocator.alloc(Item, items.len);
    defer self.allocator.free(translated);
    for (items, translated) |item, *dest| {
        dest.* = .{ .item = .{ .id = item.id, .label = item.label, .description = item.description } };
    }
    const binding = try self.allocator.create(QuickPickBinding);
    errdefer self.allocator.destroy(binding);
    binding.* = .{ .host = self, .options = options };
    try self.services.quick_input.showPick(translated, .{
        .placeholder = options.placeholder,
        .no_results_label = options.no_results_label,
        .session = .{ .match_on_description = options.match_on_description, .value = options.value },
        .cleanup = QuickPickBinding.cleanup,
        .cleanup_context = binding,
    }, QuickPickBinding.accept, binding);
}

fn hideQuickPick(context: *anyopaque) void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    self.services.quick_input.hide();
}

// A dynamic Markdown panel follows the current source. Registered image
// panes have an input resource but no text control.
fn tabBufferPath(tab: *Tab) ?[]const u8 {
    if (tab.markdown_panel) |panel| return panel.source.document.path;
    if (tab.imagePath()) |path| return path;
    if (tab.hasCustomControl() or tab.terminal_control != null) return null;
    return tab.editor.path;
}

fn hasActiveGroup(context: *anyopaque) bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.group_actions.part.activeView() != null;
}

fn hasActiveBuffer(context: *anyopaque) bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const pane = self.services.group_actions.part.activeView() orelse return false;
    return pane.activeTab() != null;
}

fn activeBufferPath(context: *anyopaque) ?[]const u8 {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const pane = self.services.group_actions.part.activeView() orelse return null;
    const tab = pane.activeTab() orelse return null;
    return tabBufferPath(tab);
}

fn transposeActiveGroup(context: *anyopaque) bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const pane = self.services.group_actions.part.activeView() orelse return false;
    self.services.group_actions.part.transposeGroup(pane);
    return true;
}

fn gotoLastAccessedBuffer(context: *anyopaque) !bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const pane = self.services.group_actions.part.activeView() orelse return false;
    const tab = pane.activeTab() orelse return false;
    const inputs = try pane.group.model.getEditors(self.allocator, .MOST_RECENTLY_ACTIVE, false);
    defer self.allocator.free(inputs);
    for (inputs) |input| {
        const previous = pane.tabForInput(input) orelse continue;
        if (previous == tab or tabBufferPath(previous) == null) continue;
        try pane.activateTab(previous);
        return true;
    }
    return false;
}

fn gotoLastModifiedBuffer(context: *anyopaque) !bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const pane = self.services.group_actions.part.activeView() orelse return false;
    const tab = pane.activeTab() orelse return false;
    const entries = self.services.history.navigationEntries(.EDITS);
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i];
        for (pane.tabs.items) |candidate| {
            if (candidate == tab) continue;
            if (!std.mem.eql(u8, tabBufferPath(candidate) orelse continue, entry.path)) continue;
            try pane.activateTab(candidate);
            return true;
        }
    }
    return false;
}

fn listOpenBuffers(context: *anyopaque, arena: Allocator) ![]extension_api.OpenBuffer {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    var result: std.ArrayList(extension_api.OpenBuffer) = .empty;
    for (self.services.group_actions.part.group_views.items) |pane| {
        for (pane.tabs.items) |tab| {
            const path = tabBufferPath(tab) orelse continue;
            try result.append(arena, .{
                .id = @intFromPtr(tab),
                .label = try arena.dupe(u8, tab.editorInput().getName()),
                .path = try arena.dupe(u8, path),
            });
        }
    }
    return result.toOwnedSlice(arena);
}

fn activateOpenBuffer(context: *anyopaque, id: usize) !void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    for (self.services.group_actions.part.group_views.items) |pane| {
        for (pane.tabs.items) |tab| {
            if (@intFromPtr(tab) != id) continue;
            self.services.group_actions.part.service.activateGroup(pane.group);
            try pane.activateTab(tab);
            return;
        }
    }
}

fn activeDiagnostics(context: *anyopaque, arena: Allocator) ![]extension_api.ActiveDiagnostic {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const pane = self.services.group_actions.part.activeView() orelse return &.{};
    const tab = pane.activeTab() orelse return &.{};
    const service = tab.editor.marker_service orelse return &.{};
    const markers = @import("../../../platform/markers/common/markers.zig");
    var resource = try markers.Resource.fromUri(arena, tab.editor.model.uri());
    defer resource.deinit(arena);
    const all = try service.read(arena, .{ .resource = resource });
    const result = try arena.alloc(extension_api.ActiveDiagnostic, all.len);
    for (all, result) |marker, *dest| {
        dest.* = .{
            .message = try arena.dupe(u8, marker.message),
            .range = Range.init(marker.start_line_number, marker.start_column, marker.end_line_number, marker.end_column),
        };
    }
    return result;
}

fn listNavigationEntries(context: *anyopaque, arena: Allocator) ![]extension_api.NavigationEntry {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const entries = self.services.history.navigationEntries(.NONE);
    var result: std.ArrayList(extension_api.NavigationEntry) = .empty;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i];
        const sel = if (entry.selection) |s| s.restore(.{}).selection else null;
        try result.append(arena, .{
            .id = @intFromPtr(entry),
            .path = try arena.dupe(u8, entry.path),
            .line = if (sel) |s| s.positionLineNumber else null,
            .column = if (sel) |s| s.positionColumn else null,
        });
    }
    return result.toOwnedSlice(arena);
}

fn restoreNavigationEntry(context: *anyopaque, id: usize) void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    for (self.services.history.navigationEntries(.NONE)) |entry| {
        if (@intFromPtr(entry) == id) {
            self.services.history.restoreEntry(entry);
            return;
        }
    }
}

fn changedFiles(context: *anyopaque, arena: Allocator) ![]extension_api.ChangedFile {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const service = (self.services.scm_service orelse return &.{}).* orelse return &.{};
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var result: std.ArrayList(extension_api.ChangedFile) = .empty;
    for (service.repositories()) |repo| {
        for (repo.provider.groups()) |group| {
            for (group.resources()) |resource| {
                const path = resource.source_path;
                if ((try seen.getOrPut(arena, path)).found_existing) continue;
                try result.append(arena, .{
                    .path = try arena.dupe(u8, path),
                    .letter = try arena.dupe(u8, resource.decorations.letter orelse ""),
                });
            }
        }
    }
    return result.toOwnedSlice(arena);
}

fn scanDirectoryFiles(io: std.Io, root: []const u8) !@import("../../services/search/node/fileSearch.zig").WalkOutcome {
    const a = std.heap.smp_allocator;
    const search = @import("../../services/search/common/search.zig");
    const FileWalker = @import("../../services/search/node/fileSearch.zig").FileWalker;
    var query = try search.FileQuery.init(a, &.{.{ .resource = root, .name = std.fs.path.basename(root) }}, .{ .ignore_symlinks = true });
    defer query.deinit();
    var walker = try FileWalker.init(a, io, &query, @import("../../services/search/node/ripgrepFileSearch.zig").rg_executable);
    defer walker.deinit();
    return walker.walk();
}

fn listFiles(context: *anyopaque, arena: Allocator, root: []const u8) ![]extension_api.FileMatch {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const dispatch = @import("../../../base/common/windowDispatch.zig");
    const path = try std.Io.Dir.cwd().realPathFileAlloc(self.services.io, root, arena);
    var result = try dispatch.workerCall(self.services.io, scanDirectoryFiles, .{ dispatch.backingIo(self.services.io), path });
    defer result.deinit();
    const matches = try arena.alloc(extension_api.FileMatch, result.matches.len);
    for (result.matches, matches) |match, *dest| {
        dest.* = .{
            .base = try arena.dupe(u8, match.base),
            .relative_path = try arena.dupe(u8, match.relative_path),
        };
    }
    return matches;
}

fn switchTab(context: *anyopaque, delta: isize) anyerror!void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    try self.services.group_actions.switchTab(delta);
}

fn getTextDocument(context: *anyopaque, path: []const u8) ?*TextModel {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    const input = self.services.editors.findOpenFileInput(self.services.io, path) orelse return null;
    return input.document.model;
}

fn getBool(context: *anyopaque, key: []const u8, default: bool) bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.configuration.getBool(key, default);
}

fn getString(context: *anyopaque, key: []const u8) ?[]const u8 {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.configuration.getString(key);
}

fn historyGoBack(context: *anyopaque) anyerror!bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.history.goBackInHistory();
}

fn historyGoForward(context: *anyopaque) anyerror!bool {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    return self.services.history.goForwardInHistory();
}

fn historyRecord(context: *anyopaque) void {
    const self: *BuiltinExtensionHost = @ptrCast(@alignCast(context));
    self.services.history.recordActiveNavigation(.NAVIGATION);
}
