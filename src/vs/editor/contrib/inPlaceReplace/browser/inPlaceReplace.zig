// Port of `src/vs/editor/contrib/inPlaceReplace/browser/inPlaceReplace.ts`.
//
// Adaptations for this port:
//  * the editor worker service is replaced by a direct call to the already
//    ported `BasicInplaceReplace`; the lookup is synchronous, so upstream's
//    `EditorState` validation after an async request is unnecessary;
//  * a window deadline replaces the browser timer that clears the decoration;
//  * the TUI dispatches Alt+. / Alt+, because terminals cannot encode the
//    upstream Ctrl+Shift+Period / Ctrl+Shift+Comma chords. The action metadata
//    still carries the upstream keybindings.
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const std = @import("std");
const Allocator = std.mem.Allocator;

const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const BasicInplaceReplace = @import("../../../common/languages/supports/inplaceReplaceSupport.zig").BasicInplaceReplace;
const editor_extensions = @import("../../../browser/editorExtensions.zig");
const EditorAction = editor_extensions.EditorAction;

pub const InPlaceReplaceResult = struct {
    range: Range,
    /// Owned by the caller.
    value: []const u8,
    selection: Selection,
    highlight_range: Range,

    pub fn deinit(self: *InPlaceReplaceResult, allocator: Allocator) void {
        allocator.free(@constCast(self.value));
    }
};

/// The controller's portable core: rejects multi-line selections, expands an
/// empty selection by one column, looks up the value set and returns the edit
/// plus the upstream selection/highlight ranges.
pub fn compute(
    allocator: Allocator,
    model: *TextModel,
    selection: Selection,
    up: bool,
) !?InPlaceReplaceResult {
    if (selection.startLineNumber != selection.endLineNumber) {
        // Can't accept a multiline selection.
        return null;
    }

    var range = Range.init(
        selection.startLineNumber,
        selection.startColumn,
        selection.endLineNumber,
        selection.endColumn,
    );
    if (range.startColumn == range.endColumn) {
        range.endColumn += 1;
    }

    var selection_text = try model.getValueInRange(range, null);
    defer selection_text.deinit();

    const maybe_word = model.getWordAtPosition(Position.init(range.startLineNumber, range.startColumn));
    if (maybe_word == null) return null;
    var word = maybe_word.?;
    defer word.deinit();

    const word_range = Range.init(
        range.startLineNumber,
        word.startColumn,
        range.startLineNumber,
        word.endColumn,
    );
    const maybe_result = try BasicInplaceReplace.INSTANCE.navigateValueSet(
        allocator,
        range,
        selection_text.items,
        word_range,
        word.word.items,
        up,
    );
    if (maybe_result == null) return null;
    const result = maybe_result.?;

    if (result.value.len == 0) {
        allocator.free(result.value);
        return null;
    }

    const highlight_range = Range.init(
        result.range.startLineNumber,
        result.range.startColumn,
        result.range.startLineNumber,
        result.range.startColumn + result.value.len,
    );

    var new_selection = selection;
    const diff = @as(isize, @intCast(result.value.len)) -
        @as(isize, @intCast(selection.endColumn - selection.startColumn));
    if (diff > 1) {
        new_selection = Selection.init(
            selection.startLineNumber,
            selection.startColumn,
            selection.endLineNumber,
            selection.endColumn + @as(usize, @intCast(diff - 1)),
        );
    }

    return .{
        .range = result.range,
        .value = result.value,
        .selection = new_selection,
        .highlight_range = highlight_range,
    };
}

pub const InPlaceReplaceUpAction = struct {
    pub const id = "editor.action.inPlaceReplace.up";
    pub const label = "Replace with Previous Value";
    pub const description = "Replace with Previous Value";
    pub const keybinding = editor_extensions.Keybinding{
        .key = ",",
        .ctrl = true,
        .shift = true,
        .weight = .editor_contrib,
        .when = "editorTextFocus",
    };

    context: *anyopaque,
    run_editor: *const fn (context: *anyopaque) anyerror!void,

    pub fn init(context: *anyopaque, run_editor: *const fn (context: *anyopaque) anyerror!void) InPlaceReplaceUpAction {
        return .{ .context = context, .run_editor = run_editor };
    }

    pub fn run(self: *InPlaceReplaceUpAction) !void {
        return self.run_editor(self.context);
    }

    pub fn editorAction(self: *InPlaceReplaceUpAction) EditorAction {
        return EditorAction.init(.{
            .id = id,
            .label = label,
            .description = description,
            .precondition = "writable",
            .keybinding = keybinding,
            .context = self,
            .run = runEditorAction,
        });
    }

    fn runEditorAction(context: *anyopaque) anyerror!void {
        const self: *InPlaceReplaceUpAction = @ptrCast(@alignCast(context));
        return self.run();
    }
};

pub const InPlaceReplaceDownAction = struct {
    pub const id = "editor.action.inPlaceReplace.down";
    pub const label = "Replace with Next Value";
    pub const description = "Replace with Next Value";
    pub const keybinding = editor_extensions.Keybinding{
        .key = ".",
        .ctrl = true,
        .shift = true,
        .weight = .editor_contrib,
        .when = "editorTextFocus",
    };

    context: *anyopaque,
    run_editor: *const fn (context: *anyopaque) anyerror!void,

    pub fn init(context: *anyopaque, run_editor: *const fn (context: *anyopaque) anyerror!void) InPlaceReplaceDownAction {
        return .{ .context = context, .run_editor = run_editor };
    }

    pub fn run(self: *InPlaceReplaceDownAction) !void {
        return self.run_editor(self.context);
    }

    pub fn editorAction(self: *InPlaceReplaceDownAction) EditorAction {
        return EditorAction.init(.{
            .id = id,
            .label = label,
            .description = description,
            .precondition = "writable",
            .keybinding = keybinding,
            .context = self,
            .run = runEditorAction,
        });
    }

    fn runEditorAction(context: *anyopaque) anyerror!void {
        const self: *InPlaceReplaceDownAction = @ptrCast(@alignCast(context));
        return self.run();
    }
};

const ActionEditor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ActionCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");
fn replacePreviousValue(editor: ICodeEditor) !void {
    _ = try inPlaceReplace(editor, false);
}
fn replaceNextValue(editor: ICodeEditor) !void {
    _ = try inPlaceReplace(editor, true);
}

const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const editor_text_focus = contextkey.Expr{ .Defined = "editorTextFocus" };

pub const editor_actions = [_]action_registry.Action2{
    ActionCommand.action(.{ .id = "editor.action.inPlaceReplace.up", .title = "Replace with Previous Value", .category = "Editor", .precondition = &ActionCommand.writable }, true, replacePreviousValue),
    ActionCommand.action(.{ .id = "editor.action.inPlaceReplace.down", .title = "Replace with Next Value", .category = "Editor", .precondition = &ActionCommand.writable }, true, replaceNextValue),
};

const InPlaceReplaceCommand = @import("inPlaceReplaceCommand.zig").InPlaceReplaceCommand;
const ICommand = @import("../../../common/editorCommon.zig").ICommand;
const command_runner = @import("../../../common/commands/commandRunner.zig");

pub fn inPlaceReplace(self: ICodeEditor, up: bool) !bool {
    const model = self.getModel() orelse return false;
    const controller = self.getContribution(InPlaceReplaceController) orelse return false;
    self.closeTypingGroup();
    const selection = self.getSelection();
    var result = (try compute(self.allocator, model, selection, up)) orelse return false;
    defer result.deinit(self.allocator);

    try self.killSecondaryCursors();
    const primary = self.getSelection();
    const before = [_]Selection{primary};
    var command = InPlaceReplaceCommand.init(result.range, result.selection, result.value);
    const after = try command_runner.executeCommands(
        self.allocator,
        model,
        &[_]?ICommand{command.interface()},
        &before,
    );
    try self.applyCommandResult(after);
    controller.decorate(result.highlight_range) catch {};

    return true;
}

pub const shortcuts = [_]ActionEditor.ShortcutAction{
    ActionEditor.ShortcutAction.initWithKeybindings("editor.action.inPlaceReplace.up", replacePreviousValue, &.{
        .{ .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_text_focus, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Comma) } },
    }),
    ActionEditor.ShortcutAction.initWithKeybindings("editor.action.inPlaceReplace.down", replaceNextValue, &.{
        .{ .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_text_focus, .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Period) } },
    }),
};

const Window = @import("../../../../base/common/windowDispatch.zig");
const time = @import("../../../../base/common/timeCompat.zig");
const ModelDecorationOptions = @import("../../../common/model.zig").ModelDecorationOptions;
/// In-place replace is rendered as an outline in the browser. A terminal cell
/// cannot draw an outline, so the view underlines the range instead.
var value_set_replacement_options = blk: {
    var options = ModelDecorationOptions.init("in-place-replace", .NeverGrowsWhenTypingAtEdges);
    options.className = "valueSetReplacement";
    options.inlineClassName = "valueSetReplacement";
    break :blk options;
};

pub const InPlaceReplaceController = struct {
    pub const ID = "editor.contrib.inPlaceReplaceController";
    editor: *ActionEditor,
    timer: Window.Task = .{},
    decoration: ?u64 = null,
    window_listener: usize = undefined,
    model_listener: usize = undefined,

    pub fn create(editor: *ActionEditor) !*InPlaceReplaceController {
        const self = try editor.allocator.create(InPlaceReplaceController);
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        self.window_listener = try editor.on_did_change_window.listen(self, bindWindow);
        errdefer editor.on_did_change_window.unlisten(self.window_listener);
        self.model_listener = try editor.on_will_change_model.listen(self, willChangeModel);
        if (editor.window_queue) |window| try bindWindow(window, self);
        return self;
    }

    fn bindWindow(window: *Window.Queue, self: *InPlaceReplaceController) !void {
        self.timer.schedule(null);
        self.timer = .{ .queue = window, .context = self, .run = onDeadline };
        if (self.decoration != null) self.timer.schedule(time.milliTimestamp(window.io) + 350);
    }

    fn decorate(self: *InPlaceReplaceController, range: Range) !void {
        const model = self.editor.getModel() orelse return;
        const ids = try model.deltaDecorations(if (self.decoration) |id| &.{id} else &.{}, &.{.{ .range = range, .options = &value_set_replacement_options }}, 5);
        defer model.getAllocator().free(ids);
        self.decoration = ids[0];
        self.timer.schedule(time.milliTimestamp(self.editor.clockIo()) + 350);
    }

    fn clear(self: *InPlaceReplaceController) void {
        self.timer.schedule(null);
        const id = self.decoration orelse return;
        self.decoration = null;
        const model = self.editor.getModel() orelse return;
        const ids = model.deltaDecorations(&.{id}, &.{}, 5) catch return;
        model.getAllocator().free(ids);
    }

    fn willChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *InPlaceReplaceController) !void {
        self.clear();
    }

    fn onDeadline(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *InPlaceReplaceController = @ptrCast(@alignCast(ctx));
        self.clear();
        return true;
    }

    pub fn dispose(self: *InPlaceReplaceController) void {
        self.editor.on_will_change_model.unlisten(self.model_listener);
        self.editor.on_did_change_window.unlisten(self.window_listener);
        self.clear();
        self.editor.allocator.destroy(self);
    }
};
