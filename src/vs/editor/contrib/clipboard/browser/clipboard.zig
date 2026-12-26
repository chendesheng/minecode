// Port of src/vs/editor/contrib/clipboard/browser/clipboard.ts.
// The registered actions serve menus, commands and keybindings. A mounted
// copy/paste controller supplies terminal clipboard events in place of
// document.execCommand. Standalone model editors use text edits directly.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");

pub const ClipboardStoredMetadata = struct {
    version: u8 = 1,
    id: ?[]const u8 = null,
    is_from_empty_selection: ?bool = null,
    is_block: ?bool = null,
    multicursor_text: ?[]const []const u8 = null,
    mode: ?[]const u8 = null,
};

pub const InMemoryClipboardMetadataManager = struct {
    last_copied_value: ?[]const u8 = null,
    last_data: ?ClipboardStoredMetadata = null,

    pub fn set(self: *InMemoryClipboardMetadataManager, copied_value: []const u8, data: ClipboardStoredMetadata) void {
        self.last_copied_value = copied_value;
        self.last_data = data;
    }

    pub fn get(self: *InMemoryClipboardMetadataManager, pasted_text: []const u8) ?ClipboardStoredMetadata {
        if (self.last_copied_value) |value| {
            if (std.mem.eql(u8, value, pasted_text)) return self.last_data;
        }
        self.last_copied_value = null;
        self.last_data = null;
        return null;
    }
};

pub const CopyOptions = struct {
    pub var force_copy_with_syntax_highlighting: bool = false;
    pub var electron_bug_workaround_copy_event_has_fired: bool = false;
};

pub const CutAction = struct {
    pub const id = "editor.action.clipboardCutAction";
    pub const label = "Cut";
    pub const description = "Cut the current selection";
};

pub const CopyAction = struct {
    pub const id = "editor.action.clipboardCopyAction";
    pub const label = "Copy";
    pub const description = "Copy the current selection";
};

pub const PasteAction = struct {
    pub const id = "editor.action.clipboardPasteAction";
    pub const label = "Paste";
    pub const description = "Paste from the clipboard";
};

pub const CopyWithSyntaxHighlightingAction = struct {
    pub const id = "editor.action.clipboardCopyWithSyntaxHighlightingAction";
    pub const label = "Copy with Syntax Highlighting";
    pub const description = "Copy the current selection with syntax highlighting";
};

test "clipboard: in-memory metadata round trip" {
    var manager = InMemoryClipboardMetadataManager{};
    const data = ClipboardStoredMetadata{ .is_block = true };
    manager.set("hello", data);
    try std.testing.expectEqual(true, manager.get("hello").?.is_block.?);
    try std.testing.expect(manager.get("other") == null);
}

const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Binding = @import("../../dropOrPasteInto/browser/pasteDropHost.zig").Binding;
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const EditorCommand = editor_extensions.EditorCommand;
const editor_extensions = @import("../../../browser/editorExtensions.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig");
const config = @import("../../../../platform/configuration/common/configuration.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const ICommand = @import("../../../common/editorCommon.zig").ICommand;
const replace = @import("../../../common/commands/replaceCommand.zig");

const Operation = enum { copy, cut, paste };

fn selectionRange(selection: Selection) Range {
    return Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
}

fn lessThan(_: void, left: Selection, right: Selection) bool {
    return @import("../../../common/core/range.zig").compareRangesUsingStarts(&selectionRange(left), &selectionRange(right)) < 0;
}

fn emptySelectionClipboard(accessor: Accessor, editor: ICodeEditor) bool {
    const configuration = accessor.get(config.configuration_service_id) catch return true;
    const value = configuration.getValueWithOverrides("editor.emptySelectionClipboard", .{ .override_identifier = editor.getModel().?.getLanguageId(), .resource = (editor.getDocument() orelse return true).path }) orelse return true;
    return value.* != .bool or value.bool;
}

fn runCopy(editor: ICodeEditor, service: clipboard.IClipboardService, empty_selection: bool, cut: bool) !void {
    const model = editor.getModel() orelse return;
    const allocator = editor.allocator;
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    support_sort.unstable(Selection, selections, {}, lessThan);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parts: std.ArrayList([]const u8) = .empty;
    var all_empty = true;
    for (selections) |selection| if (!selection.isEmpty()) {
        all_empty = false;
        break;
    };
    const eol = @import("../../../common/core/misc/eolCounter.zig").eolToString(model.getEOL());
    if (all_empty and !empty_selection) return;
    var last_line: usize = 0;
    for (selections) |selection| {
        if (all_empty) {
            if (selection.startLineNumber == last_line) continue;
            last_line = selection.startLineNumber;
            const line = try model.getLineContent(last_line);
            defer line.deinit();
            try parts.append(a, try std.mem.concat(a, u8, &.{ line.items, eol }));
        } else {
            const text = try model.getValueInRange(selectionRange(selection), null);
            defer text.deinit();
            try parts.append(a, try a.dupe(u8, text.items));
        }
    }
    const text = try std.mem.join(a, if (all_empty) "" else eol, parts.items);
    try service.writeEditorText(.{ .text = text, .linewise = all_empty, .multicursor_text = if (parts.items.len > 1) parts.items else &.{} });
    if (!cut) {
        const ranges = a.alloc(Range, selections.len) catch return;
        var count: usize = 0;
        for (selections) |selection| {
            const line = selection.startLineNumber;
            if (all_empty and count > 0 and ranges[count - 1].startLineNumber == line) continue;
            ranges[count] = if (all_empty) Range.init(line, 1, line, model.getLineMaxColumn(line)) else selectionRange(selection);
            count += 1;
        }
        editor.flashRanges(ranges[0..count]);
        return;
    }
    const commands = try a.alloc(replace.ReplaceCommand, selections.len);
    const interfaces = try a.alloc(?ICommand, selections.len);
    var previous_cut: ?Range = null;
    for (selections, commands, interfaces) |selection, *command, *iface| {
        var range = selectionRange(selection);
        if (range.isEmpty() and empty_selection) {
            const line = selection.startLineNumber;
            if (line < model.getLineCount()) {
                range = Range.init(line, 1, line + 1, 1);
            } else if (line > 1 and (previous_cut == null or previous_cut.?.endLineNumber != line)) {
                range = Range.init(line - 1, model.getLineMaxColumn(line - 1), line, model.getLineMaxColumn(line));
            } else {
                range = Range.init(line, 1, line, model.getLineMaxColumn(line));
            }
        }
        iface.* = null;
        if (range.isEmpty()) continue;
        previous_cut = range;
        command.* = replace.ReplaceCommand.init(range, "", false);
        iface.* = command.interface();
    }
    try editor.executeEditorCommands(interfaces);
}

fn runPaste(editor: ICodeEditor, service: clipboard.IClipboardService, empty_selection: bool) !void {
    const payload = service.readEditorText() orelse return;
    if (payload.text.len == 0) return;
    const allocator = editor.allocator;
    const selections = try editor.getSelections();
    defer allocator.free(selections);
    support_sort.unstable(Selection, selections, {}, lessThan);
    const commands = try allocator.alloc(replace.ReplaceCommand, selections.len);
    defer allocator.free(commands);
    const preserves = try allocator.alloc(replace.ReplaceCommandThatPreservesSelection, selections.len);
    defer allocator.free(preserves);
    const interfaces = try allocator.alloc(?ICommand, selections.len);
    defer allocator.free(interfaces);
    var split: std.ArrayList([]const u8) = .empty;
    defer split.deinit(allocator);
    var distributed = payload.multicursor_text;
    if (distributed.len != selections.len and !payload.linewise and editor.spreadMulticursorPaste() and selections.len > 1) {
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, payload.text, "\r\n"), '\n');
        while (lines.next()) |line| try split.append(allocator, std.mem.trimEnd(u8, line, "\r"));
        distributed = split.items;
    }
    const spread = selections.len > 1 and distributed.len == selections.len;
    for (selections, commands, preserves, interfaces, 0..) |selection, *command, *preserve, *iface, index| {
        const text = if (spread) distributed[index] else payload.text;
        if (!spread and payload.linewise and empty_selection and selection.isEmpty() and std.mem.indexOfScalar(u8, text, '\n') == text.len - 1) {
            preserve.* = replace.ReplaceCommandThatPreservesSelection.init(Range.init(selection.startLineNumber, 1, selection.startLineNumber, 1), text, selection, true);
            iface.* = preserve.interface();
        } else {
            command.* = replace.ReplaceCommand.init(selectionRange(selection), text, false);
            iface.* = command.interface();
        }
    }
    try editor.executeEditorCommands(interfaces);
}

const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const text_input_focus = contextkey.Expr{ .Defined = "textInputFocus" };

const copy_bindings = [_]keybindings.IKeybindingRule{.{
    .id = CopyAction.id,
    .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib),
    .when = &text_input_focus,
    // Upstream's primary copy chord. Ctrl+Insert is the classic terminal copy
    // chord and stays available on every platform.
    .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyC),
        .secondary = &.{key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Insert)},
    },
}};
const cut_bindings = [_]keybindings.IKeybindingRule{.{
    .id = CutAction.id,
    .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib),
    .when = &text_input_focus,
    .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyX),
        .secondary = &.{key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Delete)},
    },
}};
const paste_bindings = [_]keybindings.IKeybindingRule{.{
    .id = PasteAction.id,
    .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib),
    .when = &text_input_focus,
    .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyV),
        .secondary = &.{key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Insert)},
    },
}};

/// Default clip chords registered in the workbench keybinding registry with
/// `textInputFocus` so focused widget inputs and terminals keep precedence.
pub const editor_keybindings = copy_bindings ++ cut_bindings ++ paste_bindings;

fn descriptor(comptime id: []const u8, comptime label: []const u8, comptime operation: Operation) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = label, .precondition = if (operation != .copy) &EditorCommand.writable else null },
        .f1 = true,
        .menus = &.{.{
            .id = actions.menu_ids.EditorContext,
            .group = "9_cutcopypaste",
            .order = switch (operation) {
                .cut => 1,
                .copy => 2,
                .paste => 4,
            },
            .when = if (operation == .copy) null else &EditorCommand.writable,
        }},
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor) !void {
                const code_editor = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
                const editor = (code_editor.getFocusedCodeEditor() orelse code_editor.getActiveCodeEditor()) orelse return;
                if (operation != .copy and editor.isReadOnly()) return;
                if (Editor.fromInterface(editor)) |control| {
                    if (Binding.get(control)) |binding| {
                        if (!control.hasTextFocus()) return;
                        switch (operation) {
                            .paste => _ = try binding.host.pasteFromClipboard(control),
                            .copy, .cut => try binding.host.copy(control, operation == .cut),
                        }
                        return;
                    }
                }
                const service = try accessor.get(clipboard.clipboard_service_id);
                const empty = emptySelectionClipboard(accessor, editor);
                if (operation == .paste) {
                    try runPaste(editor, service.*, empty);
                } else {
                    try runCopy(editor, service.*, empty, operation == .cut);
                }
            }
        }.run,
    };
}

pub const editor_actions = [_]actions.Action2{
    descriptor(CutAction.id, CutAction.label, .cut),
    descriptor(CopyAction.id, CopyAction.label, .copy),
    descriptor(PasteAction.id, PasteAction.label, .paste),
};
