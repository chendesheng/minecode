// Port of `src/vs/editor/contrib/colorPicker/browser/standaloneColorPicker/standaloneColorPickerActions.ts`.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const Controller = @import("standaloneColorPickerController.zig").StandaloneColorPickerController;
const ICodeEditor = @import("../../../../browser/editorBrowser.zig").ICodeEditor;
const cmd = @import("../../../../browser/editorExtensions.zig").EditorCommand;
const keys = @import("../../../../../base/common/keyCodes.zig");
const ctx = @import("../../../../../platform/contextkey/common/contextkey.zig");
const weight = @backingInt(@import("../../../../../platform/keybinding/common/keybindingsRegistry.zig").KeybindingWeight.EditorContrib);
fn show(e: ICodeEditor) !void {
    if (e.getContribution(Controller)) |c| try c.showOrFocus();
}
fn hide(e: ICodeEditor) !void {
    if (e.getContribution(Controller)) |c| try c.hide();
}
fn insert(e: ICodeEditor) !void {
    if (e.getContribution(Controller)) |c| try c.insertColor();
}
const visible = ctx.Expr{ .Defined = "standaloneColorPickerVisible" };
const focused = ctx.Expr{ .Defined = "standaloneColorPickerFocused" };
pub const editor_actions = blk: {
    const a = cmd.action(.{ .id = "editor.action.showOrFocusStandaloneColorPicker", .title = "Show or Focus Standalone Color Picker" }, false, show);
    var b = cmd.action(.{ .id = "editor.action.hideColorPicker", .title = "Hide the Color Picker", .precondition = &visible }, false, hide);
    b.keybindings = &.{.{ .id = "editor.action.hideColorPicker", .weight = weight, .bindings = .{ .primary = @backingInt(keys.KeyCode.Escape) } }};
    var c = cmd.action(.{ .id = "editor.action.insertColorWithStandaloneColorPicker", .title = "Insert Color with Standalone Color Picker", .precondition = &focused }, false, insert);
    c.keybindings = &.{.{ .id = "editor.action.insertColorWithStandaloneColorPicker", .weight = weight, .bindings = .{ .primary = @backingInt(keys.KeyCode.Enter) } }};
    break :blk [_]@import("../../../../../platform/actions/common/actions.zig").Action2{ a, b, c };
};
