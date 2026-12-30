// Built-in extension API contracts.
//
// This is a focused, transport-neutral subset of the `vscode` API for
// extensions compiled into this binary. A built-in extension receives these
// interfaces, registers commands/key handlers/status entries, and never sees
// `Workbench` or `Editor`. The Node extension host keeps using the RPC actors
// under `api/browser/` and `api/common/extHost.protocol.zig`.
const ui = @import("ui");
const std = @import("std");
const Allocator = std.mem.Allocator;
const lifecycle = @import("../../../base/common/lifecycle.zig");
const contextkey = @import("../../../platform/contextkey/common/contextkey.zig");
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const Selection = @import("../../../editor/common/core/selection.zig").Selection;
const TextModel = @import("../../../editor/common/model/textModel.zig").TextModel;
const IClipboardService = @import("../../../platform/clipboard/common/clipboardService.zig").IClipboardService;

pub const IDisposable = lifecycle.IDisposable;
pub const DisposableStore = lifecycle.DisposableStore;
pub const KeyInputEvent = ui.KeyEvent;
pub const ITextEdit = @import("../../../editor/contrib/modal/common/modalHost.zig").ITextEdit;
pub const ITextEditor = @import("../../../editor/contrib/modal/common/modalHost.zig").ITextEditor;
pub const TextEditorCursorStyle = @import("../../../editor/common/config/editorOptions.zig").TextEditorCursorStyle;
pub const TextEditorCursorColors = @import("../../../editor/common/config/editorOptions.zig").TextEditorCursorColors;
pub const CursorOverride = @import("../../../editor/browser/editorBrowser.zig").CursorOverride;

pub const EditorChangeListener = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque, editor: ?ITextEditor) void,
};

pub const SelectionStatus = @import("../../common/editor.zig").SelectionStatus;
pub const SelectionFormatter = @import("../../common/editor.zig").SelectionFormatter;

pub const IEditorService = struct {
    register_selection_formatter_fn: *const fn (*anyopaque, SelectionFormatter) anyerror!IDisposable,
    context: *anyopaque,
    active_text_editor_fn: *const fn (context: *anyopaque) ?ITextEditor,
    on_did_change_active_editor_fn: *const fn (context: *anyopaque, listener: EditorChangeListener) anyerror!IDisposable,
    set_active_cursor_fn: *const fn (context: *anyopaque, cursor: ?CursorOverride) anyerror!void,
    set_active_cursor_colors_fn: *const fn (context: *anyopaque, colors: ?TextEditorCursorColors) anyerror!void,

    pub fn registerSelectionFormatter(self: IEditorService, formatter: SelectionFormatter) !IDisposable {
        return self.register_selection_formatter_fn(self.context, formatter);
    }
    pub fn activeTextEditor(self: IEditorService) ?ITextEditor {
        return self.active_text_editor_fn(self.context);
    }
    /// Temporarily overrides the active text editor's cursor style. Null
    /// releases this host's override and restores the configured option.
    pub fn setActiveCursorStyle(self: IEditorService, style: ?TextEditorCursorStyle) !void {
        try self.setActiveCursor(if (style) |value| .{ .style = value } else null);
    }
    pub fn setActiveCursor(self: IEditorService, cursor: ?CursorOverride) !void {
        try self.set_active_cursor_fn(self.context, cursor);
    }
    /// Temporarily overrides the active text editor's cursor colors. Null
    /// releases this host's override and restores the theme colors.
    pub fn setActiveCursorColors(self: IEditorService, colors: ?TextEditorCursorColors) !void {
        try self.set_active_cursor_colors_fn(self.context, colors);
    }
    pub fn onDidChangeActiveEditor(self: IEditorService, listener: EditorChangeListener) !IDisposable {
        return self.on_did_change_active_editor_fn(self.context, listener);
    }
};

pub const StatusEntryKeyHandler = struct {
    context: *anyopaque,
    handle: *const fn (context: *anyopaque, event: *const KeyInputEvent) anyerror!bool,
    reset: ?*const fn (context: *anyopaque) void = null,
};

pub const StatusEntryOptions = struct {
    alignment: @import("../../services/statusbar/browser/statusbar.zig").StatusbarAlignment = .left,
    priority: f64 = 50,
    /// Focused prompt input owned by this status entry (for example a modal
    /// extension's `:` or search prompt). Receives keys directly while the
    /// prompt has focus.
    key_handler: ?StatusEntryKeyHandler = null,
};

pub const IStatusEntry = struct {
    context: *anyopaque,
    set_text_fn: *const fn (context: *anyopaque, text: []const u8, input: ?*ui.InputBox) void,
    dispose_fn: *const fn (context: *anyopaque) void,

    pub fn setText(self: IStatusEntry, text: []const u8) void {
        self.set_text_fn(self.context, text, null);
    }
    /// The extension owns the input until it replaces the label or disposes
    /// this entry. Only native extensions can mount a terminal widget.
    pub fn setInput(self: IStatusEntry, label: []const u8, input: *ui.InputBox) void {
        self.set_text_fn(self.context, label, input);
    }
    pub fn disposable(self: IStatusEntry) IDisposable {
        return .{ .context = self.context, .disposeFn = self.dispose_fn };
    }
};

pub const TerminalOptions = struct { name: []const u8, shell_path: []const u8, shell_args: []const []const u8 };

/// The native terminal collection uses instance IDs so a disposed terminal
/// can be queried safely by compiled-in extensions.
pub const TerminalCollection = struct {
    context: *anyopaque,
    create: *const fn (*anyopaque, TerminalOptions) anyerror!usize,
    running: *const fn (*anyopaque, usize) bool,
    send_text: *const fn (*anyopaque, usize, []const u8) void,
};

/// Native built-ins can mount a passive overlay above the workbench.
/// The available area excludes the status bar. The host owns the node and
/// calls layout on attachment, main container layout and theme changes.
pub const WindowOverlay = struct {
    pub const Area = struct {
        cols: usize,
        rows: usize,
        cell_borders: bool,
        quick_input_background: ui.Color,
    };
    layout: *const fn (*ui.Node, Area) anyerror!void,
};

pub const QuickPickItem = struct {
    id: []const u8,
    label: []const u8,
    description: []const u8 = "",
};

pub const QuickPickOptions = struct {
    placeholder: []const u8 = "",
    no_results_label: []const u8 = "No matching items",
    match_on_description: bool = false,
    value: []const u8 = "",
    context: *anyopaque,
    on_accept: *const fn (context: *anyopaque, item_id: []const u8, current_value: []const u8) anyerror!void,
    on_cleanup: *const fn (context: *anyopaque, current_value: []const u8) void,
};

pub const OpenBuffer = struct {
    id: usize,
    label: []const u8,
    path: []const u8,
};

pub const ActiveDiagnostic = struct {
    message: []const u8,
    range: Range,
};

pub const IWindowService = struct {
    terminals: ?TerminalCollection = null,
    context: *anyopaque,
    create_status_entry_fn: *const fn (context: *anyopaque, id: []const u8, name: []const u8, options: StatusEntryOptions) anyerror!IStatusEntry,
    set_message_fn: *const fn (context: *anyopaque, text: []const u8) void,
    force_close_active_fn: *const fn (context: *anyopaque) anyerror!void,
    close_active_group_fn: *const fn (context: *anyopaque) anyerror!void,
    force_close_active_group_fn: *const fn (context: *anyopaque) anyerror!void,
    open_path_fn: *const fn (context: *anyopaque, path: []const u8) anyerror!void,
    switch_tab_fn: *const fn (context: *anyopaque, delta: isize) anyerror!void,
    io: ?std.Io = null,
    working_directory_fn: ?*const fn (*anyopaque) ?[]const u8 = null,
    show_overlay_fn: ?*const fn (*anyopaque, WindowOverlay) anyerror!IDisposable = null,
    show_quick_pick_fn: ?*const fn (*anyopaque, []const QuickPickItem, QuickPickOptions) anyerror!void = null,
    hide_quick_pick_fn: ?*const fn (*anyopaque) void = null,
    has_active_group_fn: ?*const fn (*anyopaque) bool = null,
    active_buffer_path_fn: ?*const fn (*anyopaque) ?[]const u8 = null,
    has_active_buffer_fn: ?*const fn (*anyopaque) bool = null,
    transpose_active_group_fn: ?*const fn (*anyopaque) bool = null,
    goto_last_accessed_buffer_fn: ?*const fn (*anyopaque) anyerror!bool = null,
    goto_last_modified_buffer_fn: ?*const fn (*anyopaque) anyerror!bool = null,
    list_open_buffers_fn: ?*const fn (*anyopaque, Allocator) anyerror![]OpenBuffer = null,
    activate_open_buffer_fn: ?*const fn (*anyopaque, usize) anyerror!void = null,
    active_diagnostics_fn: ?*const fn (*anyopaque, Allocator) anyerror![]ActiveDiagnostic = null,

    pub fn showQuickPick(self: IWindowService, items: []const QuickPickItem, options: QuickPickOptions) !void {
        const show = self.show_quick_pick_fn orelse return error.Unsupported;
        try show(self.context, items, options);
    }

    pub fn hideQuickPick(self: IWindowService) void {
        if (self.hide_quick_pick_fn) |hide| hide(self.context);
    }

    pub fn hasActiveGroup(self: IWindowService) bool {
        const check = self.has_active_group_fn orelse return false;
        return check(self.context);
    }

    pub fn hasActiveBuffer(self: IWindowService) bool {
        const check = self.has_active_buffer_fn orelse return false;
        return check(self.context);
    }

    pub fn activeBufferPath(self: IWindowService) ?[]const u8 {
        const read = self.active_buffer_path_fn orelse return null;
        return read(self.context);
    }

    pub fn transposeActiveGroup(self: IWindowService) bool {
        const transpose = self.transpose_active_group_fn orelse return false;
        return transpose(self.context);
    }

    pub fn gotoLastAccessedBuffer(self: IWindowService) !bool {
        const goto = self.goto_last_accessed_buffer_fn orelse return false;
        return goto(self.context);
    }

    pub fn gotoLastModifiedBuffer(self: IWindowService) !bool {
        const goto = self.goto_last_modified_buffer_fn orelse return false;
        return goto(self.context);
    }

    pub fn listOpenBuffers(self: IWindowService, arena: Allocator) ![]OpenBuffer {
        const list = self.list_open_buffers_fn orelse return &.{};
        return list(self.context, arena);
    }

    pub fn activateOpenBuffer(self: IWindowService, id: usize) !void {
        const activate = self.activate_open_buffer_fn orelse return;
        try activate(self.context, id);
    }

    pub fn activeDiagnostics(self: IWindowService, arena: Allocator) ![]ActiveDiagnostic {
        const list = self.active_diagnostics_fn orelse return &.{};
        return list(self.context, arena);
    }

    pub fn showOverlay(self: IWindowService, overlay: WindowOverlay) !IDisposable {
        const show = self.show_overlay_fn orelse return .none;
        return show(self.context, overlay);
    }

    pub fn createStatusEntry(self: IWindowService, id: []const u8, name: []const u8, options: StatusEntryOptions) !IStatusEntry {
        return self.create_status_entry_fn(self.context, id, name, options);
    }
    pub fn setMessage(self: IWindowService, text: []const u8) void {
        self.set_message_fn(self.context, text);
    }
    pub fn forceCloseActive(self: IWindowService) !void {
        return self.force_close_active_fn(self.context);
    }
    pub fn closeActiveGroup(self: IWindowService) !void {
        return self.close_active_group_fn(self.context);
    }

    pub fn forceCloseActiveGroup(self: IWindowService) !void {
        return self.force_close_active_group_fn(self.context);
    }
    pub fn openPath(self: IWindowService, path: []const u8) !void {
        return self.open_path_fn(self.context, path);
    }
    pub fn switchTab(self: IWindowService, delta: isize) !void {
        return self.switch_tab_fn(self.context, delta);
    }
};

pub const NavigationEntry = struct {
    id: usize,
    path: []const u8,
    line: ?usize = null,
    column: ?usize = null,
};

/// Port of the workbench `IHistoryService` subset exposed to built-ins.
/// `recordNavigation` is the TUI adapter for upstream `notifyNavigation`.
pub const IHistoryService = struct {
    context: *anyopaque,
    go_back_fn: *const fn (context: *anyopaque) anyerror!bool,
    go_forward_fn: *const fn (context: *anyopaque) anyerror!bool,
    record_navigation_fn: *const fn (context: *anyopaque) void,
    list_navigation_entries_fn: ?*const fn (context: *anyopaque, arena: Allocator) anyerror![]NavigationEntry = null,
    restore_navigation_entry_fn: ?*const fn (context: *anyopaque, id: usize) void = null,

    pub fn goBack(self: IHistoryService) !bool {
        return self.go_back_fn(self.context);
    }
    pub fn goForward(self: IHistoryService) !bool {
        return self.go_forward_fn(self.context);
    }
    pub fn recordNavigation(self: IHistoryService) void {
        self.record_navigation_fn(self.context);
    }
    pub fn listNavigationEntries(self: IHistoryService, arena: Allocator) ![]NavigationEntry {
        const list = self.list_navigation_entries_fn orelse return &.{};
        return list(self.context, arena);
    }
    pub fn restoreNavigationEntry(self: IHistoryService, id: usize) void {
        if (self.restore_navigation_entry_fn) |restore| restore(self.context, id);
    }
};

pub const ChangedFile = struct {
    path: []const u8,
    letter: []const u8,
};

pub const FileMatch = struct {
    base: []const u8,
    relative_path: []const u8,
};

pub const IWorkspaceService = struct {
    register_tunnel_provider: ?*const fn (*anyopaque, @import("../../../platform/tunnel/common/tunnel.zig").ITunnelProvider) anyerror!IDisposable = null,

    /// workspace.getConfiguration().update(key, value, ConfigurationTarget.Global)
    update_user_configuration_fn: ?*const fn (*anyopaque, []const u8, ?std.json.Value) anyerror!void = null,

    /// Looks up a document already open in the editor, as in workspace.textDocuments.
    text_document_fn: ?*const fn (*anyopaque, []const u8) ?*TextModel = null,
    changed_files_fn: ?*const fn (*anyopaque, Allocator) anyerror![]ChangedFile = null,
    list_files_fn: ?*const fn (*anyopaque, Allocator, []const u8) anyerror![]FileMatch = null,

    context: *anyopaque,
    get_bool_fn: *const fn (context: *anyopaque, key: []const u8, default: bool) bool,
    get_string_fn: *const fn (context: *anyopaque, key: []const u8) ?[]const u8,

    pub fn changedFiles(self: IWorkspaceService, arena: Allocator) ![]ChangedFile {
        const list = self.changed_files_fn orelse return &.{};
        return list(self.context, arena);
    }

    pub fn listFiles(self: IWorkspaceService, arena: Allocator, root: []const u8) ![]FileMatch {
        const list = self.list_files_fn orelse return &.{};
        return list(self.context, arena, root);
    }

    pub fn updateUserConfiguration(self: IWorkspaceService, key: []const u8, value: ?std.json.Value) !void {
        const update = self.update_user_configuration_fn orelse return error.ConfigurationUnavailable;
        try update(self.context, key, value);
    }

    pub fn registerTunnelProvider(self: IWorkspaceService, provider: @import("../../../platform/tunnel/common/tunnel.zig").ITunnelProvider) !IDisposable {
        const register = self.register_tunnel_provider orelse return error.Unsupported;
        return register(self.context, provider);
    }

    pub fn getBool(self: IWorkspaceService, key: []const u8, default: bool) bool {
        return self.get_bool_fn(self.context, key, default);
    }
    pub fn getString(self: IWorkspaceService, key: []const u8) ?[]const u8 {
        return self.get_string_fn(self.context, key);
    }
};

pub const CommandArgument = @import("../../../platform/commands/common/commands.zig").CommandArgument;
pub const CommandCompletion = @import("../../../platform/commands/common/commands.zig").Completion;
pub const TypeCommandArgs = @import("../../../platform/commands/common/commands.zig").TypeCommandArgs;

pub const CommandHandler = struct {
    category: []const u8 = "",
    context: *anyopaque,
    run: *const fn (context: *anyopaque) anyerror!void,
    run_with_argument: ?*const fn (context: *anyopaque, argument: CommandArgument) anyerror!void = null,
    /// When false, registers on the command stack without adding a Command
    /// Palette entry (used for internal overrides like `"type"`).
    show_in_palette: bool = true,
};

pub const LocationLink = @import("../../../editor/common/languages.zig").LocationLink;

pub const LocationProviderCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror![]const LocationLink) void,
};

pub const ICommandService = struct {
    /// Typed executeCommand overload for the language provider API. The supplied
    /// arena owns the result and its resource strings.
    locations_fn: ?*const fn (*anyopaque, Allocator, []const u8, *TextModel, Position) anyerror![]const LocationLink = null,
    request_locations_fn: ?*const fn (*anyopaque, Allocator, []const u8, *TextModel, Position, LocationProviderCallback) anyerror!?IDisposable = null,

    context: *anyopaque,
    register_fn: *const fn (context: *anyopaque, id: []const u8, label: []const u8, handler: CommandHandler) anyerror!IDisposable,
    execute_fn: *const fn (context: *anyopaque, id: []const u8) anyerror!bool,
    execute_with_argument_fn: ?*const fn (context: *anyopaque, id: []const u8, argument: CommandArgument) anyerror!bool = null,
    execute_with_completion_fn: ?*const fn (context: *anyopaque, id: []const u8, completion: CommandCompletion) anyerror!void = null,

    pub fn requestLocationProvider(self: ICommandService, arena: Allocator, id: []const u8, model: *TextModel, position: Position, callback: LocationProviderCallback) !?IDisposable {
        if (self.request_locations_fn) |request| return request(self.context, arena, id, model, position, callback);
        callback.complete(callback.context, self.executeLocationProvider(arena, id, model, position));
        return null;
    }

    pub fn executeLocationProvider(self: ICommandService, arena: Allocator, id: []const u8, model: *TextModel, position: Position) ![]const LocationLink {
        const run = self.locations_fn orelse return error.UnknownCommand;
        return run(self.context, arena, id, model, position);
    }

    pub fn register(self: ICommandService, id: []const u8, label: []const u8, handler: CommandHandler) !IDisposable {
        return self.register_fn(self.context, id, label, handler);
    }
    pub fn execute(self: ICommandService, id: []const u8) !bool {
        return self.execute_fn(self.context, id);
    }
    pub fn executeWithArgument(self: ICommandService, id: []const u8, argument: CommandArgument) !bool {
        if (self.execute_with_argument_fn) |call| return call(self.context, id, argument);
        return self.execute(id);
    }
    pub fn executeWithCompletion(self: ICommandService, id: []const u8, completion: CommandCompletion) !void {
        if (self.execute_with_completion_fn) |call| return call(self.context, id, completion);
        _ = try self.execute(id);
        completion.finish(completion.context, null);
    }
};

pub const KeybindingRule = struct {
    command: []const u8,
    key: []const u8,
    when: ?[]const u8 = null,
    args: ?std.json.Value = null,
};

pub const CurrentChord = @import("../../../platform/keybinding/common/abstractKeybindingService.zig").CurrentChord;
pub const KeyCaptureHandler = struct {
    context: *anyopaque,
    handle: *const fn (context: *anyopaque, event: *const KeyInputEvent) anyerror!bool,
};

pub const IKeybindingService = struct {
    on_did_change_chords: ?*@import("../../../base/common/event.zig").Emitter([]const CurrentChord) = null,
    /// Fired after terminal key resolution. Prefixes can discard their
    /// arguments even when the terminating key was unbound or overridden.
    on_did_dispatch: ?*@import("../../../base/common/event.zig").Emitter(void) = null,
    cancel_chord_fn: ?*const fn (*anyopaque) void = null,
    set_key_capture_fn: ?*const fn (*anyopaque, *const anyopaque, ?KeyCaptureHandler) void = null,
    context: *anyopaque,
    register_fn: *const fn (context: *anyopaque, rule: KeybindingRule) anyerror!IDisposable,
    register_many_fn: ?*const fn (context: *anyopaque, rules: []const KeybindingRule) anyerror!IDisposable = null,

    pub fn setKeyCapture(self: IKeybindingService, owner: *const anyopaque, handler: ?KeyCaptureHandler) void {
        if (self.set_key_capture_fn) |set_capture| set_capture(self.context, owner, handler);
    }

    pub fn register(self: IKeybindingService, rule: KeybindingRule) !IDisposable {
        return self.register_fn(self.context, rule);
    }

    pub fn registerMany(self: IKeybindingService, allocator: Allocator, rules: []const KeybindingRule) !IDisposable {
        if (rules.len == 0) return .none;
        if (self.register_many_fn) |register_many| return register_many(self.context, rules);
        const Batch = struct {
            allocator: Allocator,
            store: DisposableStore,

            fn dispose(ctx: *anyopaque) void {
                const batch: *@This() = @ptrCast(@alignCast(ctx));
                batch.store.deinit();
                batch.allocator.destroy(batch);
            }
        };
        const batch = try allocator.create(Batch);
        errdefer allocator.destroy(batch);
        batch.* = .{ .allocator = allocator, .store = DisposableStore.init(allocator) };
        errdefer batch.store.deinit();
        for (rules) |rule| batch.store.add(try self.register(rule));
        return .{ .context = batch, .disposeFn = Batch.dispose };
    }
};

pub const IContextKey = contextkey.IContextKey;
pub const IContextKeyService = contextkey.IContextKeyService;

/// Everything a built-in extension can see. Fields are interface values, not
/// concrete services; the host implementation owns the adapters.
pub const IExtensionContext = struct {
    allocator: Allocator,
    disposables: *DisposableStore,
    commands: ICommandService,
    context_keys: ?IContextKeyService = null,
    keybindings: ?IKeybindingService = null,
    editors: IEditorService,
    window: IWindowService,
    workspace: IWorkspaceService,
    history: IHistoryService,
    clipboard: IClipboardService,
};

pub const IBuiltinExtension = struct {
    context: *anyopaque,
    id: []const u8,
    display_name: []const u8,
    version: []const u8,
    activate_fn: *const fn (context: *anyopaque, api: *const IExtensionContext) anyerror!void,
    deactivate_fn: *const fn (context: *anyopaque) void,

    pub fn activate(self: *const IBuiltinExtension, api: *const IExtensionContext) !void {
        return self.activate_fn(self.context, api);
    }
    pub fn deactivate(self: *const IBuiltinExtension) void {
        self.deactivate_fn(self.context);
    }
};
