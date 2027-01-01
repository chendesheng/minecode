const indentation_actions = @import("../../../../editor/contrib/indentation/browser/indentation.zig");
// Port of the editor-status contribution in
// `src/vs/workbench/browser/parts/editor/editorStatus.ts`.
//
// The browser class listens to editor groups, computes the selection,
// indentation, encoding, EOL and language labels, and registers the commands
// that open the corresponding quick picks. The terminal port keeps the same
// controller shape: It owns the status-bar entries and the picker actions, and
// the active pane supplies an IEditorStatusTarget. A pooled Multi Diff
// widget can release its model before the pane itself closes.
// ChangeEncodingAction chains native quick picks without the browser focus
// delay. Populate the native picker before yielding to the worker so
// keyboard focus and list layout survive the asynchronous suggestion.
// setPickItems retains any filter typed during the detection read.

const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const std = @import("std");
const Allocator = std.mem.Allocator;
const StatusbarService = @import("../statusbar/statusbarPart.zig").StatusbarService;
const EntryAccessor = @import("../statusbar/statusbarPart.zig").EntryAccessor;
const quick_input_service = @import("../../../../platform/quickinput/browser/quickInputService.zig");
const QuickInputService = quick_input_service.QuickInputService;
const QuickPickItem = @import("../../../../platform/quickinput/common/quickInput.zig").QuickPickItem;
const QuickPick = @import("../../../../platform/quickinput/browser/quickInput.zig").QuickPick;
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const TextFileEditorModel = @import("../../../services/textfile/common/textFileEditorModel.zig").TextFileEditorModel;
const EncodingMode = TextFileEditorModel.EncodingMode;
const encoding_mod = @import("../../../services/textfile/common/encoding.zig");
const EOL = @import("../../../../editor/common/core/misc/eolCounter.zig").EOL;
pub const LanguageNameIdPair = @import("../../../../editor/common/services/languageService.zig").LanguageNameIdPair;
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const Position = @import("../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const CursorColumns = @import("../../../../editor/common/core/cursorColumns.zig").CursorColumns;
const ICursorPositionChangedEvent = @import("../../../../editor/common/cursorEvents.zig").ICursorPositionChangedEvent;
const ModelContentChangedEvent = @import("../../../../editor/common/textModelEvents.zig").ModelContentChangedEvent;
const ModelOptionsChangedEvent = @import("../../../../editor/common/textModelEvents.zig").ModelOptionsChangedEvent;
const ModelLanguageChangedEvent = @import("../../../../editor/common/textModelEvents.zig").ModelLanguageChangedEvent;

pub const goto_line_command = "workbench.action.gotoLine";
pub const change_indentation_command = "workbench.action.editor.changeIndentation";
pub const change_encoding_command = "workbench.action.editor.changeEncoding";
pub const change_eol_command = "workbench.action.editor.changeEOL";
pub const change_language_mode_command = "workbench.action.editor.changeLanguageMode";

pub const SelectionStatus = @import("../../../common/editor.zig").SelectionStatus;
const SelectionFormatter = @import("../../../common/editor.zig").SelectionFormatter;

pub const IndentationStatus = struct {
    tab_size: usize = 4,
    indent_size: usize = 4,
    insert_spaces: bool = true,
};

pub const StatusChange = enum { selection, indentation, encoding, eol, language };
pub const StatusListener = struct {
    context: *anyopaque,
    on_change: *const fn (*anyopaque, StatusChange) void,
    on_dispose: *const fn (*anyopaque) void,
};
const TabFocus = @import("../../../../editor/browser/config/tabFocus.zig").TabFocus;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const EditorService = @import("../../../services/editor/browser/editorService.zig").EditorService;
const Tab = @import("editorPane.zig").Tab;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

pub const IEditorStatusTarget = struct {
    context: *anyopaque,
    selection: *const fn (context: *anyopaque) SelectionStatus,
    indentation: *const fn (context: *anyopaque) IndentationStatus,
    eol: *const fn (context: *anyopaque) EOL,
    encoding: *const fn (context: *anyopaque) []const u8,
    language_id: *const fn (context: *anyopaque) []const u8,
    language_name: *const fn (context: *anyopaque) []const u8,
    languages: *const fn (context: *anyopaque, allocator: Allocator) anyerror![]const LanguageNameIdPair,
    goto_line: *const fn (context: *anyopaque, line: usize, column: usize) anyerror!void,
    change_indentation: *const fn (context: *anyopaque, tab_size: usize, insert_spaces: bool, display_only: bool) void,
    detect_indentation: *const fn (context: *anyopaque) void,
    indentation_to_spaces: *const fn (context: *anyopaque) anyerror!void,
    indentation_to_tabs: *const fn (context: *anyopaque) anyerror!void,
    set_eol: *const fn (context: *anyopaque, eol: EOL) anyerror!void,
    set_encoding: *const fn (*anyopaque, encoding_mod.Encoding, EncodingMode) anyerror!void,
    set_language: *const fn (context: *anyopaque, language_id: []const u8) anyerror!void,
    subscribe: ?*const fn (*anyopaque, Allocator, StatusListener) anyerror!IDisposable = null,
};

pub const EditorStatus = struct {
    allocator: Allocator,
    statusbar: *StatusbarService,
    quick_input: *QuickInputService,
    target: ?IEditorStatusTarget = null,
    active_editor_listeners: IDisposable = .none,
    editor_service: ?EditorService = null,
    active_pane: ?*Tab = null,
    pane_dispose_listener: ?usize = null,
    control_listener: ?SignalSubscription = null,
    active_listener: ?usize = null,
    visible_listener: ?usize = null,
    tab_focus: ?*TabFocus = null,
    configuration_service: ?configuration.IConfigurationService = null,
    tab_focus_config_listener: ?SignalSubscription = null,
    tab_focus_listener: ?SignalSubscription = null,
    tab_focus_accessor: ?EntryAccessor = null,
    selection_accessor: ?EntryAccessor = null,
    indentation_accessor: ?EntryAccessor = null,
    encoding_accessor: ?EntryAccessor = null,
    eol_accessor: ?EntryAccessor = null,
    language_accessor: ?EntryAccessor = null,
    selection_formatter: ?SelectionFormatter = null,
    selection_buf: [128]u8 = undefined,
    indentation_buf: [64]u8 = undefined,
    picker_arena: std.heap.ArenaAllocator,
    pending_indent_insert_spaces: bool = true,
    pending_indent_display_only: bool = false,
    dialog_service: ?dialogs.IDialogService = null,
    encoding_mode: EncodingMode = .decode,
    reopen_confirmation: ?dialogs.IDialogHandle = null,
    reopen_encoding: encoding_mod.Encoding = .utf8,

    const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
    const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

    pub fn actionDescriptors(self: *EditorStatus) [5]Action2 {
        return .{
            self.action(goto_line_command, "Go to Line/Column...", "Go", commandGotoLine),
            self.action(change_indentation_command, "Change Indentation", "Editor", commandChangeIndentation),
            self.action(change_encoding_command, "Change File Encoding", "Editor", commandChangeEncoding),
            self.action(change_eol_command, "Change End of Line Sequence", "Editor", commandChangeEOL),
            self.action(change_language_mode_command, "Change Language Mode", "Editor", commandChangeLanguageMode),
        };
    }

    fn action(self: *EditorStatus, id: []const u8, title: []const u8, category: []const u8, comptime callback: fn (*anyopaque) anyerror!void) Action2 {
        return .{
            .command = .{ .id = id, .title = title, .category = category },
            .f1 = true,
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, _: ServicesAccessor) !void {
                    try callback(context);
                }
            }.run,
        };
    }

    pub fn init(
        allocator: Allocator,
        statusbar: *StatusbarService,
        quick_input: *QuickInputService,
    ) !*EditorStatus {
        const self = try allocator.create(EditorStatus);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .statusbar = statusbar,
            .quick_input = quick_input,
            .picker_arena = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer self.picker_arena.deinit();

        self.selection_accessor = try statusbar.addEntry(.{
            .name = "Editor Selection",
            .text = "",
            .tooltip = "Go to Line/Column",
            .command = .{ .id = goto_line_command },
        }, "status.editor.selection", .right, .{ .number = 100.5 });
        self.indentation_accessor = try statusbar.addEntry(.{
            .name = "Editor Indentation",
            .text = "",
            .tooltip = "Select Indentation",
            .command = .{ .id = change_indentation_command },
        }, "status.editor.indentation", .right, .{ .number = 100.4 });
        self.encoding_accessor = try statusbar.addEntry(.{
            .name = "Editor Encoding",
            .text = "",
            .tooltip = "Select Encoding",
            .command = .{ .id = change_encoding_command },
        }, "status.editor.encoding", .right, .{ .number = 100.3 });
        self.eol_accessor = try statusbar.addEntry(.{
            .name = "Editor End of Line",
            .text = "",
            .tooltip = "Select End of Line Sequence",
            .command = .{ .id = change_eol_command },
        }, "status.editor.eol", .right, .{ .number = 100.2 });
        self.language_accessor = try statusbar.addEntry(.{
            .name = "Editor Language",
            .text = "",
            .tooltip = "Select Language Mode",
            .command = .{ .id = change_language_mode_command },
        }, "status.editor.mode", .right, .{ .number = 100.1 });
        return self;
    }

    pub fn deinit(self: *EditorStatus) void {
        if (self.tab_focus_config_listener) |listener| listener.dispose();
        if (self.tab_focus_listener) |listener| listener.dispose();
        if (self.tab_focus_accessor) |accessor| accessor.dispose();
        self.active_editor_listeners.dispose();
        self.detachActivePane();
        if (self.editor_service) |service| {
            if (self.active_listener) |id| service.onDidActiveEditorChange().unlisten(id);
            if (self.visible_listener) |id| service.onDidVisibleEditorsChange().unlisten(id);
        }
        self.picker_arena.deinit();
        self.allocator.destroy(self);
    }

    pub fn bindTabFocus(self: *EditorStatus, mode: *TabFocus, service: configuration.IConfigurationService) !void {
        self.configuration_service = service;
        self.tab_focus = mode;
        self.tab_focus_listener = try mode.on_did_change_tab_focus.listenDisposable(self, onTabFocusModeChange);
        if (service.on_did_change_configuration) |changes| {
            self.tab_focus_config_listener = try changes.listenDisposable(self, onTabFocusConfigurationChange);
        }
        try self.applyTabFocusMode();
    }

    fn onTabFocusConfigurationChange(change: configuration.Change, self: *EditorStatus) !void {
        const reset = change.source == .DEFAULT and change.keys.len == 0;
        if (reset or configuration.affectsConfiguration(change, "editor.tabFocusMode")) try self.applyTabFocusMode();
    }

    fn applyTabFocusMode(self: *EditorStatus) !void {
        const enabled = self.configuration_service.?.getBool("editor.tabFocusMode", false);
        try self.tab_focus.?.setTabFocusMode(enabled);
        try onTabFocusModeChange(enabled, self);
    }

    fn onTabFocusModeChange(visible: bool, self: *EditorStatus) !void {
        if (visible) {
            if (self.tab_focus_accessor == null) {
                self.tab_focus_accessor = try self.statusbar.addEntry(.{
                    .name = "Accessibility Mode",
                    .text = "Tab Moves Focus",
                    .tooltip = "Disable Accessibility Mode",
                    .command = .{ .id = "editor.action.toggleTabFocusMode" },
                    .kind = .prominent,
                }, "status.editor.tabFocusMode", .right, .{ .number = 100.7 });
            }
        } else if (self.tab_focus_accessor) |accessor| {
            accessor.dispose();
            self.tab_focus_accessor = null;
        }
    }

    /// Mirrors EditorStatus.registerListeners and updateStatusBar. The
    /// terminal also signals visibility changes for virtualized controls.
    pub fn bindActiveEditor(self: *EditorStatus, service: EditorService) !void {
        self.editor_service = service;
        self.active_listener = try service.onDidActiveEditorChange().listen(self, onActiveEditorChanged);
        self.visible_listener = try service.onDidVisibleEditorsChange().listen(self, onVisibleEditorsChanged);
        try self.updateActiveEditor();
    }

    fn onActiveEditorChanged(_: ?*EditorInput, self: *EditorStatus) !void {
        try self.updateActiveEditor();
    }
    fn onVisibleEditorsChanged(_: void, self: *EditorStatus) !void {
        try self.updateActiveEditor();
    }
    fn detachActivePane(self: *EditorStatus) void {
        if (self.reopen_confirmation) |handle| {
            self.reopen_confirmation = null;
            handle.cancel();
        }
        if (self.active_pane) |pane| {
            if (self.pane_dispose_listener) |id| pane.unlistenWillDispose(id);
        }
        if (self.control_listener) |listener| listener.dispose();
        self.control_listener = null;
        self.active_pane = null;
        self.pane_dispose_listener = null;
    }

    fn onActivePaneDisposed(_: void, self: *EditorStatus) !void {
        self.detachActivePane();
        try self.update(null);
    }

    fn updateActiveEditor(self: *EditorStatus) !void {
        const service = self.editor_service orelse return;
        const pane = service.activeEditorPane();
        if (pane != self.active_pane) {
            self.detachActivePane();
            if (pane) |active| {
                self.pane_dispose_listener = try active.listenWillDispose(self, onActivePaneDisposed);
                self.active_pane = active;
                errdefer self.detachActivePane();
                self.control_listener = try active.interface().on_did_change_control.?.listenSignal(self, updateActiveEditor);
            }
        }
        const editor = if (pane) |active| active.codeEditorControl() else null;
        try self.update(if (editor != null and editor.?.hasModel()) createTarget(editor.?) else null);
    }

    fn onTargetDisposed(context: *anyopaque) void {
        const self: *EditorStatus = @ptrCast(@alignCast(context));
        self.update(null) catch {};
    }

    fn onTargetChanged(context: *anyopaque, change: StatusChange) void {
        const self: *EditorStatus = @ptrCast(@alignCast(context));
        if (self.target) |target| self.updateStatusElement(target, change);
    }

    /// Updates the visible labels from the active editor. A null target hides
    /// the editor-status entries, matching upstream when no code editor is
    /// active.
    pub fn update(self: *EditorStatus, target: ?IEditorStatusTarget) !void {
        const previous = if (self.target) |value| value.context else null;
        const next = if (target) |value| value.context else null;
        if (previous != next) {
            self.active_editor_listeners.dispose();
            self.active_editor_listeners = .none;
            self.target = target;
            if (target) |value| {
                if (value.subscribe) |subscribe| self.active_editor_listeners = try subscribe(value.context, self.allocator, .{
                    .context = self,
                    .on_change = onTargetChanged,
                    .on_dispose = onTargetDisposed,
                });
            }
        } else self.target = target;

        const value = target orelse {
            setText(self.selection_accessor, "");
            setText(self.indentation_accessor, "");
            setText(self.encoding_accessor, "");
            setText(self.eol_accessor, "");
            setText(self.language_accessor, "");
            return;
        };
        inline for (std.meta.tags(StatusChange)) |change| self.updateStatusElement(value, change);
    }

    fn updateStatusElement(self: *EditorStatus, value: IEditorStatusTarget, change: StatusChange) void {
        switch (change) {
            .selection => updateEntry(
                self.selection_accessor,
                "Editor Selection",
                "Go to Line/Column",
                goto_line_command,
                self.selectionLabel(value.selection(value.context)),
            ),
            .indentation => updateEntry(
                self.indentation_accessor,
                "Editor Indentation",
                "Select Indentation",
                change_indentation_command,
                self.indentationLabel(value.indentation(value.context)),
            ),
            .encoding => updateEntry(
                self.encoding_accessor,
                "Editor Encoding",
                "Select Encoding",
                change_encoding_command,
                encodingLabel(value.encoding(value.context)),
            ),
            .eol => updateEntry(
                self.eol_accessor,
                "Editor End of Line",
                "Select End of Line Sequence",
                change_eol_command,
                eolLabel(value.eol(value.context)),
            ),
            .language => updateEntry(
                self.language_accessor,
                "Editor Language",
                "Select Language Mode",
                change_language_mode_command,
                value.language_name(value.context),
            ),
        }
    }

    /// A native extension may change the label while this contribution
    /// retains ownership of the entry, visibility, command and subscriptions.
    pub fn registerSelectionFormatter(self: *EditorStatus, formatter: SelectionFormatter) !IDisposable {
        if (self.selection_formatter != null) return error.SelectionFormatterAlreadyRegistered;
        self.selection_formatter = formatter;
        if (self.target) |target| self.updateStatusElement(target, .selection);
        return IDisposable.from(EditorStatus, self, clearSelectionFormatter);
    }

    fn clearSelectionFormatter(self: *EditorStatus) void {
        self.selection_formatter = null;
        if (self.target) |target| self.updateStatusElement(target, .selection);
    }

    fn selectionLabel(self: *EditorStatus, status: SelectionStatus) []const u8 {
        if (status.selections == 0) return "";
        if (self.selection_formatter) |formatter| return formatter(&self.selection_buf, status);
        if (status.selections == 1) {
            if (status.characters > 0) {
                return std.fmt.bufPrint(
                    &self.selection_buf,
                    "Ln {d}, Col {d} ({d} selected)",
                    .{ status.line, status.column, status.characters },
                ) catch "";
            }
            return std.fmt.bufPrint(
                &self.selection_buf,
                "Ln {d}, Col {d}",
                .{ status.line, status.column },
            ) catch "";
        }
        if (status.characters > 0) {
            return std.fmt.bufPrint(
                &self.selection_buf,
                "{d} selections ({d} selected)",
                .{ status.selections, status.characters },
            ) catch "";
        }
        return std.fmt.bufPrint(
            &self.selection_buf,
            "{d} selections",
            .{status.selections},
        ) catch "";
    }

    fn indentationLabel(self: *EditorStatus, status: IndentationStatus) []const u8 {
        if (!status.insert_spaces) {
            return std.fmt.bufPrint(
                &self.indentation_buf,
                "Tab Size: {d}",
                .{status.tab_size},
            ) catch "";
        }
        if (status.tab_size == status.indent_size) {
            return std.fmt.bufPrint(
                &self.indentation_buf,
                "Spaces: {d}",
                .{status.indent_size},
            ) catch "";
        }
        return std.fmt.bufPrint(
            &self.indentation_buf,
            "Spaces: {d} (Tab Size: {d})",
            .{ status.indent_size, status.tab_size },
        ) catch "";
    }

    fn updateEntry(
        accessor: ?EntryAccessor,
        name: []const u8,
        tooltip: []const u8,
        command: []const u8,
        text: []const u8,
    ) void {
        if (accessor) |value| {
            value.update(.{
                .name = name,
                .text = text,
                .aria_label = text,
                .tooltip = tooltip,
                .command = .{ .id = command },
            });
        }
    }

    fn setText(accessor: ?EntryAccessor, text: []const u8) void {
        if (accessor) |value| {
            value.update(.{ .name = "", .text = text, .aria_label = text });
        }
    }

    pub fn showGotoLinePicker(self: *EditorStatus) !void {
        try self.quick_input.showPick(
            &.{},
            .{ .placeholder = "Go to Line/Column", .allow_free_input = true },
            onGotoLineAccepted,
            self,
        );
    }

    pub fn showIndentationPicker(self: *EditorStatus) !void {
        const items = [_]QuickPickItem{
            .{ .item = .{ .id = "spaces", .label = "Indent Using Spaces" } },
            .{ .item = .{ .id = "tabs", .label = "Indent Using Tabs" } },
            .{ .item = .{ .id = "tab_size", .label = "Change Tab Display Size" } },
            .{ .item = .{ .id = "detect", .label = "Detect Indentation" } },
            .{ .item = .{ .id = "to_spaces", .label = "Convert Indentation to Spaces" } },
            .{ .item = .{ .id = "to_tabs", .label = "Convert Indentation to Tabs" } },
        };
        try self.quick_input.showPick(
            &items,
            .{ .placeholder = "Select Action" },
            onIndentationAction,
            self,
        );
    }

    fn showTabSizePicker(self: *EditorStatus) !void {
        const items = [_]QuickPickItem{
            .{ .item = .{ .id = "1", .label = "1" } },
            .{ .item = .{ .id = "2", .label = "2" } },
            .{ .item = .{ .id = "3", .label = "3" } },
            .{ .item = .{ .id = "4", .label = "4" } },
            .{ .item = .{ .id = "5", .label = "5" } },
            .{ .item = .{ .id = "6", .label = "6" } },
            .{ .item = .{ .id = "7", .label = "7" } },
            .{ .item = .{ .id = "8", .label = "8" } },
        };
        try self.quick_input.showPick(
            &items,
            .{ .placeholder = "Select Tab Size" },
            onTabSizeAccepted,
            self,
        );
    }

    pub fn showEOLPicker(self: *EditorStatus) !void {
        const current = if (self.target) |target| target.eol(target.context) else .LF;
        const items = [_]QuickPickItem{
            .{ .item = .{ .id = "lf", .label = "LF" } },
            .{ .item = .{ .id = "crlf", .label = "CRLF" } },
        };
        try self.quick_input.showPick(
            &items,
            .{
                .placeholder = "Select End of Line Sequence",
                .active_id = if (current == .CRLF) "crlf" else "lf",
            },
            onEOLAccepted,
            self,
        );
    }

    pub fn showLanguagePicker(self: *EditorStatus) !void {
        const target = self.target orelse return;
        _ = self.picker_arena.reset(.retain_capacity);
        const arena = self.picker_arena.allocator();
        const languages = try target.languages(target.context, arena);
        var items: std.ArrayList(QuickPickItem) = .empty;
        for (languages) |entry| {
            try items.append(arena, .{ .item = .{
                .id = entry.languageId,
                .label = entry.languageName,
                .description = try std.fmt.allocPrint(arena, "({s})", .{entry.languageId}),
            } });
        }
        try self.quick_input.showPick(
            items.items,
            .{
                .placeholder = "Select Language Mode",
                .active_id = target.language_id(target.context),
                .no_results_label = "No matching languages",
            },
            onLanguageAccepted,
            self,
        );
    }

    pub fn showEncodingPicker(self: *EditorStatus) !void {
        const pane = self.active_pane orelse return self.encodingMessage("No text editor active at this time");
        const editor = pane.codeEditorControl() orelse return self.encodingMessage("No text editor active at this time");
        if (std.mem.eql(u8, editor.model.uri().scheme, "untitled")) return self.pickEncoding(.encode);
        if (TextFileEditorModel.fromDocument(editor.document) == null) return self.encodingMessage("No file active at this time");
        if (editor.read_only or pane.input.isReadonly()) return self.pickEncoding(.decode);
        try self.quick_input.showPick(&.{
            .{ .item = .{ .id = "decode", .label = "Reopen with Encoding" } },
            .{ .item = .{ .id = "encode", .label = "Save with Encoding" } },
        }, .{ .placeholder = "Select Action" }, onEncodingAction, self);
    }

    fn encodingMessage(self: *EditorStatus, message: []const u8) !void {
        try self.quick_input.showPick(&.{.{ .item = .{ .id = "message", .label = message } }}, .{}, struct {
            fn accept(_: *anyopaque, _: *QuickPick) !void {}
        }.accept, self);
    }

    fn pickEncoding(self: *EditorStatus, mode: EncodingMode) !void {
        const target = self.target orelse return;
        const editor = (self.active_pane orelse return).codeEditorControl() orelse return;
        const current = std.meta.stringToEnum(encoding_mod.Encoding, target.encoding(target.context)) orelse .utf8;
        const text_file = @import("../../../services/textfile/common/textFileService.zig");
        const options = text_file.ReadEncoding.forResource(self.configuration_service, editor.document.path);
        const configured = options.configured;
        self.encoding_mode = mode;
        const input = self.quick_input;
        var items: [encoding_mod.supported_encodings.len + 1]QuickPickItem = undefined;
        const active_id = if (current == .utf8_with_bom and mode == .decode) "utf8" else current.info().id;
        try input.showPick(encodingPicks(&items, mode, configured, null), .{
            .placeholder = if (mode == .decode) "Select File Encoding to Reopen File" else "Select File Encoding to Save with",
            .active_id = active_id,
        }, onEncodingAccepted, self);

        const model = TextFileEditorModel.fromDocument(editor.document) orelse return;
        const allocator = self.allocator;
        const path = try allocator.dupe(u8, editor.document.path);
        defer allocator.free(path);
        const io = if (model.window) |window| window.io else model.text_files.files.io;
        const guessed = @import("../../../../base/common/windowDispatch.zig").workerCall(io, text_file.TextFileService.guessEncoding, .{ model.text_files, path, options }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (!input.isVisible() or input.handler_context != @as(*anyopaque, self) or input.handler != onEncodingAccepted) return;
        if (self.active_pane == null or self.active_pane.?.codeEditorControl() != editor) return input.hide();
        if (guessed == configured) return;
        const picker = input.pickerRef();
        const selected = if (picker.activeItem()) |item| item.id else null;
        const restore = if (current == guessed and current == .utf8_with_bom and picker.value.items.len == 0) "utf8" else selected;
        try input.setPickItems(encodingPicks(&items, mode, configured, guessed), restore);
    }

    fn encodingPicks(items: *[encoding_mod.supported_encodings.len + 1]QuickPickItem, mode: EncodingMode, configured: encoding_mod.Encoding, guessed: ?encoding_mod.Encoding) []const QuickPickItem {
        var count: usize = 0;
        if (guessed) |value| {
            const info = value.info();
            items[0] = .{ .item = .{ .id = info.id, .label = info.label, .description = "Guessed from content" } };
            items[1] = .{ .separator = .{} };
            count = 2;
        }
        for ([_]bool{ true, false }) |first| {
            for (encoding_mod.supported_encodings) |entry| {
                if (entry.encoding == guessed or (entry.encoding == configured) != first or (mode == .decode and entry.encode_only)) continue;
                items[count] = .{ .item = .{ .id = entry.id, .label = entry.label, .description = entry.id } };
                count += 1;
            }
        }
        return items[0..count];
    }

    fn focusActiveEditor(self: *EditorStatus) void {
        const editors = self.editor_service orelse return;
        const group = editors.part.activeView() orelse return;
        group.focus();
    }

    fn refreshed(self: *EditorStatus) void {
        self.update(self.target) catch {};
        self.focusActiveEditor();
    }
};

pub fn commandGotoLine(context: *anyopaque) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    try self.showGotoLinePicker();
}

pub fn commandChangeIndentation(context: *anyopaque) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    try self.showIndentationPicker();
}

pub fn commandChangeEncoding(context: *anyopaque) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    try self.showEncodingPicker();
}

pub fn commandChangeEOL(context: *anyopaque) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    try self.showEOLPicker();
}

pub fn commandChangeLanguageMode(context: *anyopaque) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    try self.showLanguagePicker();
}

fn onGotoLineAccepted(context: *anyopaque, picker: *QuickPick) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    const target = self.target orelse return;
    const value = std.mem.trim(u8, picker.value.items, " \t");
    if (value.len == 0) return;

    var line_text = value;
    var column_text: ?[]const u8 = null;
    if (std.mem.indexOfAny(u8, value, ":,")) |separator| {
        line_text = value[0..separator];
        column_text = value[separator + 1 ..];
    }
    const requested_line = std.fmt.parseInt(
        usize,
        std.mem.trim(u8, line_text, " \t"),
        10,
    ) catch return;
    var column: usize = 1;
    if (column_text) |text| {
        const trimmed = std.mem.trim(u8, text, " \t");
        if (trimmed.len > 0) {
            const requested_column = std.fmt.parseInt(usize, trimmed, 10) catch return;
            column = @max(requested_column, 1);
        }
    }
    try target.goto_line(target.context, requested_line, column);
    self.refreshed();
}

fn onIndentationAction(context: *anyopaque, picker: *QuickPick) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    if (self.target == null) return;
    // EditorStatus focuses the active text control before running an
    // indentation action, including actions that open the tab-size picker.
    self.focusActiveEditor();
    const target = self.target orelse return;
    const item = picker.selectedItem() orelse return;
    const options = target.indentation(target.context);

    if (std.mem.eql(u8, item.id, "spaces")) {
        self.pending_indent_insert_spaces = true;
        self.pending_indent_display_only = false;
        try self.showTabSizePicker();
        return;
    }
    if (std.mem.eql(u8, item.id, "tabs")) {
        target.change_indentation(target.context, options.tab_size, false, false);
    } else if (std.mem.eql(u8, item.id, "tab_size")) {
        self.pending_indent_insert_spaces = options.insert_spaces;
        self.pending_indent_display_only = true;
        try self.showTabSizePicker();
        return;
    } else if (std.mem.eql(u8, item.id, "detect")) {
        target.detect_indentation(target.context);
    } else if (std.mem.eql(u8, item.id, "to_spaces")) {
        try target.indentation_to_spaces(target.context);
    } else if (std.mem.eql(u8, item.id, "to_tabs")) {
        try target.indentation_to_tabs(target.context);
    } else {
        return;
    }
    self.update(self.target) catch {};
}

fn onTabSizeAccepted(context: *anyopaque, picker: *QuickPick) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    const target = self.target orelse return;
    const item = picker.selectedItem() orelse return;
    const size = std.fmt.parseInt(usize, item.id, 10) catch return;
    target.change_indentation(
        target.context,
        size,
        self.pending_indent_insert_spaces,
        self.pending_indent_display_only,
    );
    self.refreshed();
}

fn onEOLAccepted(context: *anyopaque, picker: *QuickPick) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    const target = self.target orelse return;
    const item = picker.selectedItem() orelse return;
    const eol: EOL = if (std.mem.eql(u8, item.id, "crlf")) .CRLF else .LF;
    try target.set_eol(target.context, eol);
    self.refreshed();
}

fn onLanguageAccepted(context: *anyopaque, picker: *QuickPick) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    const target = self.target orelse return;
    const item = picker.selectedItem() orelse return;
    try target.set_language(target.context, item.id);
    self.refreshed();
}

fn onEncodingAction(context: *anyopaque, picker: *QuickPick) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    const item = picker.selectedItem() orelse return;
    try self.pickEncoding(std.meta.stringToEnum(EncodingMode, item.id) orelse return);
}

fn onEncodingAccepted(context: *anyopaque, picker: *QuickPick) anyerror!void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    const target = self.target orelse return;
    const item = picker.selectedItem() orelse return;
    const encoding = encoding_mod.Encoding.fromId(item.id) orelse return;
    const editor = (self.active_pane orelse return).codeEditorControl() orelse return;
    if (self.encoding_mode == .decode and editor.document.isDirty()) {
        const service = self.dialog_service orelse return error.DirtyTextDocument;
        self.reopen_encoding = encoding;
        self.reopen_confirmation = try service.confirm(.{
            .message = "Do you want to revert the active text editor and reopen with a different encoding?",
            .detail = "This will discard any unsaved changes.",
            .primary_button = "Discard Changes and Reopen",
        }, .{ .context = self, .complete = onReopenConfirmed });
        return;
    }
    try target.set_encoding(target.context, encoding, self.encoding_mode);
    self.refreshed();
}

fn onReopenConfirmed(context: *anyopaque, result: dialogs.IConfirmationResult) void {
    const self: *EditorStatus = @ptrCast(@alignCast(context));
    self.reopen_confirmation = null;
    if (!result.confirmed) return;
    const editor = (self.active_pane orelse return).codeEditorControl() orelse return;
    const model = TextFileEditorModel.fromDocument(editor.document) orelse return;
    model.revert(false) catch |err| return reportReopenError(model, err);
    model.setEncoding(self.reopen_encoding, .decode) catch |err| return reportReopenError(model, err);
    self.refreshed();
}

fn reportReopenError(model: *TextFileEditorModel, err: anyerror) void {
    if (model.text_files.notifications) |notifications| notifications.err(.{ .text = @errorName(err) });
}

fn eolLabel(eol: EOL) []const u8 {
    return if (eol == .CRLF) "CRLF" else "LF";
}

fn encodingLabel(encoding_name: []const u8) []const u8 {
    const encoding = std.meta.stringToEnum(encoding_mod.Encoding, encoding_name) orelse return "UTF-8";
    return encoding.info().short;
}

// ---------------------------------------------------------------------------
// Active-editor status projection
//
// Upstream `EditorStatus` reads the active code editor and the text-file
// service directly. The terminal controller implements that projection here,
// over the editor's public model/view API, so the editor widget does not
// import the status contribution. Encoding detection and the resolved
// encoding identity belong to the workbench text file model; the document
// exposes the current identity.
// ---------------------------------------------------------------------------

pub fn createTarget(editor: *Editor) IEditorStatusTarget {
    return .{
        .context = editor,
        .selection = statusSelection,
        .indentation = statusIndentation,
        .eol = statusEOL,
        .encoding = statusEncoding,
        .language_id = statusLanguageId,
        .language_name = statusLanguageName,
        .languages = statusLanguages,
        .goto_line = statusGotoLine,
        .change_indentation = statusChangeIndentation,
        .detect_indentation = statusDetectIndentation,
        .indentation_to_spaces = statusIndentationToSpaces,
        .indentation_to_tabs = statusIndentationToTabs,
        .set_eol = statusSetEOL,
        .set_encoding = statusSetEncoding,
        .set_language = statusSetLanguage,
        .subscribe = statusSubscribe,
    };
}

const StatusSubscription = struct {
    allocator: Allocator,
    editor: *Editor,
    listener: StatusListener,
    cursor_id: usize = undefined,
    content_id: usize = undefined,
    options_id: usize = undefined,
    language_id: usize = undefined,
    encoding: ?SignalSubscription = null,
    will_change: SignalSubscription = undefined,
    changed: SignalSubscription = undefined,
    will_dispose: SignalSubscription = undefined,

    fn dispose(self: *StatusSubscription) void {
        self.will_dispose.dispose();
        self.changed.dispose();
        self.will_change.dispose();
        self.detachEncoding();
        self.editor.on_did_change_cursor_position.unlisten(self.cursor_id);
        self.editor.on_did_change_model_content.unlisten(self.content_id);
        self.editor.on_did_change_model_options.unlisten(self.options_id);
        self.editor.on_did_change_model_language.unlisten(self.language_id);
        self.allocator.destroy(self);
    }

    fn onDispose(self: *StatusSubscription) !void {
        self.listener.on_dispose(self.listener.context);
    }

    fn detachEncoding(self: *StatusSubscription) void {
        if (self.encoding) |listener| listener.dispose();
        self.encoding = null;
    }

    fn onWillChangeModel(self: *StatusSubscription) !void {
        self.detachEncoding();
    }

    fn onModelChanged(self: *StatusSubscription) !void {
        if (!self.editor.hasModel()) return self.onDispose();
        self.encoding = try self.editor.document.on_did_change_encoding.listenDisposable(self, onEncoding);
        inline for (std.meta.tags(StatusChange)) |change| self.notify(change);
    }

    fn notify(self: *StatusSubscription, change: StatusChange) void {
        self.listener.on_change(self.listener.context, change);
    }

    fn onCursor(_: ICursorPositionChangedEvent, self: *StatusSubscription) !void {
        self.notify(.selection);
    }
    fn onContent(event: ModelContentChangedEvent, self: *StatusSubscription) !void {
        self.notify(.eol);
        const selections = try self.editor.getSelections();
        defer self.editor.allocator.free(selections);
        for (event.changes.items) |change| {
            for (selections) |selection| {
                const range = Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
                if (@import("../../../../editor/common/core/range.zig").areIntersecting(&range, &change.range)) {
                    self.notify(.selection);
                    return;
                }
            }
        }
    }
    fn onOptions(_: ModelOptionsChangedEvent, self: *StatusSubscription) !void {
        self.notify(.indentation);
    }
    fn onLanguage(_: ModelLanguageChangedEvent, self: *StatusSubscription) !void {
        self.notify(.language);
    }
    fn onEncoding(_: void, self: *StatusSubscription) !void {
        self.notify(.encoding);
    }
};

fn statusSubscribe(context: *anyopaque, allocator: Allocator, listener: StatusListener) !IDisposable {
    const editor: *Editor = @ptrCast(@alignCast(context));
    const subscription = try allocator.create(StatusSubscription);
    errdefer allocator.destroy(subscription);
    subscription.* = .{ .allocator = allocator, .editor = editor, .listener = listener };
    subscription.cursor_id = try editor.on_did_change_cursor_position.listen(subscription, StatusSubscription.onCursor);
    errdefer editor.on_did_change_cursor_position.unlisten(subscription.cursor_id);
    subscription.content_id = try editor.on_did_change_model_content.listen(subscription, StatusSubscription.onContent);
    errdefer editor.on_did_change_model_content.unlisten(subscription.content_id);
    subscription.options_id = try editor.on_did_change_model_options.listen(subscription, StatusSubscription.onOptions);
    errdefer editor.on_did_change_model_options.unlisten(subscription.options_id);
    subscription.language_id = try editor.on_did_change_model_language.listen(subscription, StatusSubscription.onLanguage);
    errdefer editor.on_did_change_model_language.unlisten(subscription.language_id);
    subscription.will_change = try editor.on_will_change_model.listenSignal(subscription, StatusSubscription.onWillChangeModel);
    errdefer subscription.will_change.dispose();
    subscription.changed = try editor.on_did_change_model.listenSignal(subscription, StatusSubscription.onModelChanged);
    errdefer subscription.changed.dispose();
    subscription.will_dispose = try editor.on_will_dispose.listenSignal(subscription, StatusSubscription.onDispose);
    errdefer subscription.will_dispose.dispose();
    subscription.encoding = try editor.document.on_did_change_encoding.listenDisposable(subscription, StatusSubscription.onEncoding);
    return IDisposable.from(StatusSubscription, subscription, StatusSubscription.dispose);
}

fn statusSelection(context: *anyopaque) SelectionStatus {
    const editor: *Editor = @ptrCast(@alignCast(context));
    const selections = editor.getSelections() catch return .{};
    defer editor.allocator.free(selections);
    if (selections.len == 0) return .{};

    var characters: usize = 0;
    for (selections) |selection| {
        characters += editor.model.getCharacterCountInRange(
            Range.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            ),
            null,
        );
    }

    const selection = selections[0];
    const position = Position.init(selection.positionLineNumber, selection.positionColumn);
    const line = editor.model.getLineContent(position.lineNumber) catch null;
    defer if (line) |value| value.deinit();
    const column = if (line) |value|
        CursorColumns.toStatusbarColumn(value.items, position.column, editor.tabSize())
    else
        position.column;
    // Diff snapshot editors report the display line (the gutter number), not
    // the model line; filler rows have no line of their own.
    var display_line = position.lineNumber;
    const view_position = editor.viewPositionOfModelPosition(position);
    if (editor.displayLineNumber(view_position.lineNumber)) |value| {
        display_line = value;
    }
    return .{
        .line = display_line,
        .column = column,
        .selections = selections.len,
        .primary_index = selection.documentIndex(selections),
        .characters = characters,
    };
}

fn statusIndentation(context: *anyopaque) IndentationStatus {
    const editor: *Editor = @ptrCast(@alignCast(context));
    const options = editor.model.getOptions();
    return .{
        .tab_size = options.tabSize,
        .indent_size = options.indentSize,
        .insert_spaces = options.insertSpaces,
    };
}

fn statusEOL(context: *anyopaque) EOL {
    const editor: *Editor = @ptrCast(@alignCast(context));
    return editor.model.getEOL();
}

fn statusEncoding(context: *anyopaque) []const u8 {
    const editor: *Editor = @ptrCast(@alignCast(context));
    return editor.document.encodingName();
}

fn statusLanguageId(context: *anyopaque) []const u8 {
    const editor: *Editor = @ptrCast(@alignCast(context));
    return editor.languageId();
}

fn statusLanguageName(context: *anyopaque) []const u8 {
    const editor: *Editor = @ptrCast(@alignCast(context));
    return editor.language_service.getLanguageName(editor.languageId()) orelse editor.languageId();
}

fn statusLanguages(context: *anyopaque, allocator: Allocator) ![]const LanguageNameIdPair {
    const editor: *Editor = @ptrCast(@alignCast(context));
    return editor.language_service.getSortedRegisteredLanguageNames(allocator);
}

fn statusGotoLine(context: *anyopaque, line: usize, column: usize) !void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    const line_number = @min(@max(line, 1), editor.model.getLineCount());
    const column_number = @min(
        @max(column, 1),
        editor.model.getLineMaxColumn(line_number),
    );
    try editor.setCursorPosition(Position.init(line_number, column_number));
    editor.ensureCursorVisible();
}

fn statusChangeIndentation(context: *anyopaque, tab_size: usize, insert_spaces: bool, display_only: bool) void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    if (editor.read_only) return;
    indentation_actions.changeIndentationInEditor(editor.interface(), tab_size, insert_spaces, display_only);
}

fn statusDetectIndentation(context: *anyopaque) void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    if (editor.read_only) return;
    indentation_actions.detectIndentationInEditor(editor.interface());
}

fn statusIndentationToSpaces(context: *anyopaque) !void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    try indentation_actions.indentationToSpaces(editor.interface());
}

fn statusIndentationToTabs(context: *anyopaque) !void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    try indentation_actions.indentationToTabs(editor.interface());
}

fn statusSetEOL(context: *anyopaque, eol: EOL) !void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    if (editor.read_only) return error.ReadOnly;
    if (editor.model.getEOL() == eol) return;
    editor.pushUndoStop();
    try editor.model.pushEOL(eol);
    editor.pushUndoStop();
}

fn statusSetEncoding(context: *anyopaque, encoding: encoding_mod.Encoding, mode: EncodingMode) !void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    if (mode == .encode and editor.read_only) return error.ReadOnly;
    if (std.mem.eql(u8, editor.model.uri().scheme, "untitled")) {
        if (mode == .encode) editor.setEncoding(@tagName(encoding));
        return;
    }
    const model = TextFileEditorModel.fromDocument(editor.document) orelse return error.NoFileEditor;
    try model.setEncoding(encoding, mode);
}

fn statusSetLanguage(context: *anyopaque, language_id: []const u8) !void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    try editor.setLanguage(language_id);
}

test "EditorStatus: active target reports the snapshot display line" {
    const editor = try Editor.createFromText(std.testing.allocator, std.testing.io, "one\ntwo", "snapshot.txt", 40, 6);
    defer {
        editor.deinit();
        std.testing.allocator.destroy(editor);
    }
    const map = [_]?usize{ 10, null };
    editor.setLineNumberMap(&map);
    try editor.setCursorPosition(.{ .lineNumber = 1, .column = 1 });
    const target = createTarget(editor);
    try std.testing.expectEqual(@as(usize, 10), target.selection(target.context).line);
    editor.clearLineNumberMap();
    try std.testing.expectEqual(@as(usize, 1), target.selection(target.context).line);
}

test "EditorStatus: retained widget follows its new model and releases the target on unbind" {
    const a = std.testing.allocator;
    const editor = try Editor.createFromText(a, std.testing.io, "first", "one.txt", 40, 6);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    const old = editor.document;
    old.retain();
    defer old.release();
    const next = try editor_mod.EditorDocument.createFromText(a, std.testing.io, "two.txt", "second", try std.Uri.parse("test:/two.txt"));
    defer next.release();
    const Observer = struct {
        languages: usize = 0,
        subscription: IDisposable = .none,
        fn changed(ctx: *anyopaque, change: StatusChange) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (change == .language) self.languages += 1;
        }
        fn detach(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.subscription.dispose();
            self.subscription = .none;
        }
    };
    var observer: Observer = .{};
    observer.subscription = try statusSubscribe(editor, a, .{ .context = &observer, .on_change = Observer.changed, .on_dispose = Observer.detach });
    defer observer.subscription.dispose();
    try editor.setModel(next);
    const after_swap = observer.languages;
    try std.testing.expect(after_swap > 0);
    old.model.setLanguage("markdown");
    try std.testing.expectEqual(after_swap, observer.languages);
    next.model.setLanguage("json");
    try std.testing.expectEqual(after_swap + 1, observer.languages);
    try editor.setModel(null);
    try editor.setModel(old);
    old.model.setLanguage("json");
    try std.testing.expectEqual(after_swap + 1, observer.languages);
}
