// Port of the portable parts of
// `src/vs/editor/contrib/indentation/browser/indentation.ts`.
//
// A pick callback retains the action's model until completion through a
// document disposal listener. The window queue replaces browser setTimeout.
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const std = @import("std");
const Allocator = std.mem.Allocator;

const edit_operation = @import("../../../common/core/editOperation.zig");
const ISingleEditOperation = edit_operation.ISingleEditOperation;
const Range = @import("../../../common/core/range.zig").Range;
const selection_mod = @import("../../../common/core/selection.zig");
const Selection = selection_mod.Selection;

const editor_common = @import("../../../common/editorCommon.zig");
const ICursorStateComputerData = editor_common.ICursorStateComputerData;
const IEditOperationBuilder = editor_common.IEditOperationBuilder;
const ICommand = editor_common.ICommand;
const commandOf = editor_common.commandOf;

const registry = @import("../../../common/languages/languageConfigurationRegistry.zig");
const ILanguageConfigurationService = registry.ILanguageConfigurationService;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;

const common_indentation = @import("../common/indentation.zig");

fn appendOwnedText(builder: IEditOperationBuilder, range: Range, text: []const u8) !void {
    try builder.addEditOperation(range, text, false);
}

pub fn getIndentationEditOperations(
    arena: Allocator,
    model: *TextModel,
    builder: IEditOperationBuilder,
    tab_size: usize,
    tabs_to_spaces: bool,
) !void {
    if (model.getLineCount() == 1 and model.getLineMaxColumn(1) == 1) return;

    var line_number: usize = 1;
    while (line_number <= model.getLineCount()) : (line_number += 1) {
        var last_indentation_column = model.getLineFirstNonWhitespaceColumn(line_number) catch 0;
        if (last_indentation_column == 0) {
            last_indentation_column = model.getLineMaxColumn(line_number);
        }
        if (last_indentation_column == 1) continue;

        const original_range = Range.init(line_number, 1, line_number, last_indentation_column);
        const original = try model.getValueInRange(original_range, null);
        defer original.deinit();

        var converted: std.ArrayList(u8) = .empty;
        if (tabs_to_spaces) {
            for (original.items) |ch| {
                if (ch == '\t') {
                    try converted.appendNTimes(arena, ' ', tab_size);
                } else {
                    try converted.append(arena, ch);
                }
            }
        } else {
            var spaces: usize = 0;
            for (original.items) |ch| {
                if (ch == ' ') {
                    spaces += 1;
                    if (spaces == tab_size) {
                        try converted.append(arena, '\t');
                        spaces = 0;
                    }
                } else {
                    while (spaces > 0) : (spaces -= 1) try converted.append(arena, ' ');
                    try converted.append(arena, ch);
                }
            }
            while (spaces > 0) : (spaces -= 1) try converted.append(arena, ' ');
        }

        if (!std.mem.eql(u8, original.items, converted.items)) {
            try appendOwnedText(builder, original_range, converted.items);
        }
    }
}

pub const IndentationToSpacesCommand = struct {
    allocator: Allocator,
    selection: Selection,
    tab_size: usize,
    selection_id: ?u64 = null,

    pub fn init(allocator: Allocator, selection: Selection, tab_size: usize) IndentationToSpacesCommand {
        return .{ .allocator = allocator, .selection = selection, .tab_size = tab_size };
    }

    /// Type-erased command interface used by the command runner.
    pub fn interface(self: *IndentationToSpacesCommand) ICommand {
        return commandOf(IndentationToSpacesCommand).of(self);
    }

    pub fn getEditOperations(self: *IndentationToSpacesCommand, model: *TextModel, builder: IEditOperationBuilder) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();

        self.selection_id = builder.trackSelection(self.selection);
        try getIndentationEditOperations(arena_state.allocator(), model, builder, self.tab_size, true);
    }

    pub fn computeCursorState(self: *IndentationToSpacesCommand, model: *TextModel, helper: ICursorStateComputerData) !Selection {
        _ = model;
        return helper.getTrackedSelection(self.selection_id orelse return self.selection);
    }
};

pub const IndentationToTabsCommand = struct {
    allocator: Allocator,
    selection: Selection,
    tab_size: usize,
    selection_id: ?u64 = null,

    pub fn init(allocator: Allocator, selection: Selection, tab_size: usize) IndentationToTabsCommand {
        return .{ .allocator = allocator, .selection = selection, .tab_size = tab_size };
    }

    /// Type-erased command interface used by the command runner.
    pub fn interface(self: *IndentationToTabsCommand) ICommand {
        return commandOf(IndentationToTabsCommand).of(self);
    }

    pub fn getEditOperations(self: *IndentationToTabsCommand, model: *TextModel, builder: IEditOperationBuilder) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();

        self.selection_id = builder.trackSelection(self.selection);
        try getIndentationEditOperations(arena_state.allocator(), model, builder, self.tab_size, false);
    }

    pub fn computeCursorState(self: *IndentationToTabsCommand, model: *TextModel, helper: ICursorStateComputerData) !Selection {
        _ = model;
        return helper.getTrackedSelection(self.selection_id orelse return self.selection);
    }
};

pub fn reindentLines(
    arena: Allocator,
    model: *TextModel,
    language_configuration_service: ILanguageConfigurationService,
) !std.ArrayList(ISingleEditOperation) {
    return common_indentation.getReindentEditOperations(
        arena,
        model,
        language_configuration_service,
        1,
        model.getLineCount(),
    );
}

pub fn reindentSelectedLines(
    arena: Allocator,
    model: *TextModel,
    language_configuration_service: ILanguageConfigurationService,
    selections: []const Selection,
) !std.ArrayList(ISingleEditOperation) {
    var edits: std.ArrayList(ISingleEditOperation) = .empty;
    errdefer edits.deinit(arena);

    for (selections) |selection| {
        var start_line_number = selection.startLineNumber;
        var end_line_number = selection.endLineNumber;

        if (start_line_number != end_line_number and selection.endColumn == 1) {
            end_line_number -= 1;
        }

        if (start_line_number == 1) {
            if (start_line_number == end_line_number) continue;
        } else {
            start_line_number -= 1;
        }

        var line_edits = try common_indentation.getReindentEditOperations(
            arena,
            model,
            language_configuration_service,
            start_line_number,
            end_line_number,
        );
        defer line_edits.deinit(arena);
        try edits.appendSlice(arena, line_edits.items);
    }

    return edits;
}

pub fn detectIndentation(model: *TextModel) void {
    const options = model.getOptions();
    model.detectIndentation(options.insertSpaces, options.tabSize);
}

pub fn changeIndentation(model: *TextModel, tab_size: usize, insert_spaces: bool, display_size_only: bool) void {
    if (display_size_only) {
        model.updateOptions(.{
            .tabSize = tab_size,
            .indentSize = null,
            .insertSpaces = null,
            .trimAutoWhitespace = null,
            .bracketColorizationOptions = null,
        });
    } else {
        model.updateOptions(.{
            .tabSize = tab_size,
            .indentSize = .{ .number = @intCast(tab_size) },
            .insertSpaces = insert_spaces,
            .trimAutoWhitespace = null,
            .bracketColorizationOptions = null,
        });
    }
}

comptime {
    _ = commandOf(IndentationToSpacesCommand).of;
    _ = commandOf(IndentationToTabsCommand).of;
}

const ActionEditor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ActionCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");

pub const conversion_actions = [_]action_registry.Action2{
    ActionCommand.action(.{ .id = "editor.action.indentationToSpaces", .title = "Convert Indentation to Spaces", .category = "Editor", .precondition = &ActionCommand.writable }, true, indentationToSpaces),
    ActionCommand.action(.{ .id = "editor.action.indentationToTabs", .title = "Convert Indentation to Tabs", .category = "Editor", .precondition = &ActionCommand.writable }, true, indentationToTabs),
};

const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const editor_text_focus = contextkey.Expr{ .Defined = "editorTextFocus" };

pub const reindent_actions = [_]action_registry.Action2{
    ActionCommand.action(.{ .id = "editor.action.reindentlines", .title = "Reindent Lines", .category = "Editor", .precondition = &ActionCommand.writable }, true, reindentLinesInEditor),
    ActionCommand.action(.{ .id = "editor.action.reindentselectedlines", .title = "Reindent Selected Lines", .category = "Editor", .precondition = &ActionCommand.writable }, true, reindentSelectedLinesInEditor),
};

pub const detect_action = ActionCommand.action(.{ .id = "editor.action.detectIndentation", .title = "Detect Indentation from Content", .category = "Editor" }, false, runDetectIndentation);

fn runDetectIndentation(editor: ICodeEditor) !void {
    detectIndentationInEditor(editor);
}

const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const config = @import("../../../../platform/configuration/common/configuration.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

pub const size_actions = [_]action_registry.Action2{
    sizeAction("editor.action.indentUsingSpaces", "Indent Using Spaces", true, false),
    sizeAction("editor.action.indentUsingTabs", "Indent Using Tabs", false, false),
    sizeAction("editor.action.changeTabDisplaySize", "Change Tab Display Size", true, true),
};

fn sizeAction(comptime id: []const u8, comptime title: []const u8, comptime insert_spaces: bool, comptime display_size_only: bool) action_registry.Action2 {
    return .{
        .command = .{ .id = id, .title = title },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor) !void {
                const editors = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
                const editor = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor() orelse return;
                const service = try accessor.get(quick_input.quick_input_service_id);
                const configuration = try accessor.get(config.configuration_service_id);
                const document = editor.getDocument() orelse return;
                const value = configuration.getValueWithOverrides("editor.tabSize", .{ .resource = document.path, .override_identifier = document.model.getLanguageId() });
                const configured: usize = if (value) |v| if (v.* == .integer and v.integer > 0) @intCast(v.integer) else 4 else 4;
                try ChangeIndentationSizeAction.run(editor, service.*, configured, insert_spaces, display_size_only);
            }
        }.run,
    };
}

pub const ChangeIndentationSizeAction = struct {
    const labels = [_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8" };
    const Session = struct {
        allocator: Allocator,
        editor: ?ICodeEditor,
        document: ?*@import("../../../common/services/editorDocument.zig").EditorDocument,
        editor_listener: ?usize = null,
        document_listener: ?usize = null,
        service: quick_input.IQuickInputService,
        task: @import("../../../../base/common/windowDispatch.zig").Task = .{},
        items: [8]quick_input.QuickPickItem = undefined,
        active_id: []const u8,
        insert_spaces: bool,
        display_size_only: bool,

        fn destroy(self: *Session) void {
            if (self.editor_listener) |id| self.editor.?.onWillDispose().unlisten(id);
            if (self.document_listener) |id| self.document.?.on_will_dispose.unlisten(id);
            self.allocator.destroy(self);
        }

        fn editorDisposed(_: void, self: *Session) !void {
            self.editor_listener = null;
            self.editor = null;
        }

        fn documentDisposed(_: void, self: *Session) !void {
            self.document_listener = null;
            self.document = null;
            // Once pick has opened, its completion owns the session.
            if (self.task.at != null) {
                self.task.cancel();
                self.destroy();
            }
        }

        fn show(context: *anyopaque, _: i64, _: bool) bool {
            const self: *Session = @ptrCast(@alignCast(context));
            self.service.pick(&self.items, .{ .placeholder = "Select Tab Size for Current File", .active_id = self.active_id }, selected, self) catch |err| {
                self.destroy();
                std.log.scoped(.indentation).warn("Cannot show tab size picker: {s}", .{@errorName(err)});
                return false;
            };
            return true;
        }

        fn selected(context: *anyopaque, item: ?*const quick_input.Item) !void {
            const self: *Session = @ptrCast(@alignCast(context));
            defer self.destroy();
            const document = self.document orelse return;
            const pick = item orelse return;
            const size = std.fmt.parseUnsigned(usize, pick.id, 10) catch return;
            changeIndentation(document.model, size, self.insert_spaces, self.display_size_only);
            if (self.editor) |editor| if (editor.getDocument() == document) {
                editor.refreshCursorOptions();
                editor.ensureCursorVisible();
            };
        }
    };

    fn run(editor: ICodeEditor, service: quick_input.IQuickInputService, configured: usize, insert_spaces: bool, display_size_only: bool) !void {
        const document = editor.getDocument() orelse return;
        const queue = editor.windowQueue() orelse return;
        const current = document.model.getOptions().tabSize;
        const session = try editor.allocator.create(Session);
        session.* = .{
            .allocator = editor.allocator,
            .editor = editor,
            .document = document,
            .service = service,
            .task = .{ .queue = queue, .context = session, .run = Session.show },
            .active_id = labels[@min(@max(current, 1), 8) - 1],
            .insert_spaces = insert_spaces,
            .display_size_only = display_size_only,
        };
        errdefer session.destroy();
        session.editor_listener = try editor.onWillDispose().listen(session, Session.editorDisposed);
        session.document_listener = try document.on_will_dispose.listen(session, Session.documentDisposed);
        for (&session.items, labels, 1..) |*item, label, size| {
            item.* = .{ .item = .{ .id = label, .label = label, .description = if (size == configured and size == current) "Configured Tab Size" else if (size == configured) "Default Tab Size" else if (size == current) "Current Tab Size" else "" } };
        }
        session.task.schedule(@import("../../../../base/common/timeCompat.zig").milliTimestamp(queue.io) + 50);
    }
};

pub fn reindentLinesInEditor(self: ICodeEditor) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();

    var edits = try reindentLines(
        arena_state.allocator(),
        self.getModel() orelse return,
        (self.getDocument() orelse return).language_config_service.interface(),
    );
    defer edits.deinit(arena_state.allocator());
    if (edits.items.len == 0) return;

    try self.applyEditOperations(edits.items);
    self.pushUndoStop();
}

pub fn reindentSelectedLinesInEditor(self: ICodeEditor) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();

    const selections = try self.getSelections();
    defer self.allocator.free(selections);

    var edits = try reindentSelectedLines(
        arena_state.allocator(),
        self.getModel() orelse return,
        (self.getDocument() orelse return).language_config_service.interface(),
        selections,
    );
    defer edits.deinit(arena_state.allocator());
    if (edits.items.len == 0) return;

    try self.applyEditOperations(edits.items);
    self.pushUndoStop();
}

pub fn indentationToSpaces(self: ICodeEditor) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    const selection = self.getSelection();
    var command = IndentationToSpacesCommand.init(self.allocator, selection, self.cursorConfiguration().tabSize);
    try self.executeEditorCommands(&[_]?ICommand{command.interface()});
    (self.getModel() orelse return).updateOptions(.{
        .tabSize = null,
        .indentSize = null,
        .insertSpaces = true,
        .trimAutoWhitespace = null,
        .bracketColorizationOptions = null,
    });
    self.refreshCursorOptions();
}

pub fn indentationToTabs(self: ICodeEditor) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    self.closeTypingGroup();
    const selection = self.getSelection();
    var command = IndentationToTabsCommand.init(self.allocator, selection, self.cursorConfiguration().tabSize);
    try self.executeEditorCommands(&[_]?ICommand{command.interface()});
    (self.getModel() orelse return).updateOptions(.{
        .tabSize = null,
        .indentSize = null,
        .insertSpaces = false,
        .trimAutoWhitespace = null,
        .bracketColorizationOptions = null,
    });
    self.refreshCursorOptions();
}

pub fn detectIndentationInEditor(self: ICodeEditor) void {
    detectIndentation(self.getModel() orelse return);
    self.refreshCursorOptions();
    self.ensureCursorVisible();
}

pub fn changeIndentationInEditor(self: ICodeEditor, tab_size: usize, insert_spaces: bool, display_size_only: bool) void {
    changeIndentation(self.getModel() orelse return, tab_size, insert_spaces, display_size_only);
    self.refreshCursorOptions();
    self.ensureCursorVisible();
}

pub const shortcuts = [_]ActionEditor.ShortcutAction{
    ActionEditor.ShortcutAction.initWithKeybindings("editor.action.reindentlines", reindentLinesInEditor, &.{
        .{ .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_text_focus, .bindings = .{ .primary = key_codes.KeyMod.Shift | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyR) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.action.reindentselectedlines", reindentSelectedLinesInEditor, &.{
        .{ .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_text_focus, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyR) } },
    }),
    ActionEditor.ShortcutAction.init("editor.action.indentationToSpaces", indentationToSpaces),
    ActionEditor.ShortcutAction.init("editor.action.indentationToTabs", indentationToTabs),
};
