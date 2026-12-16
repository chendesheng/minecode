// Port of src/vs/workbench/contrib/mergeEditor/browser/commands/commands.ts.
// The four terminal shortcuts are Minecode defaults. The pin supplies the
// actions, precondition and editor-title navigation order.
const editor = @import("../../../../common/editor.zig");
const editor_service = @import("../../../../services/editor/common/editorService.zig");
const actions = @import("../../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Expr = @import("../../../../../platform/contextkey/common/contextkey.zig").Expr;
const keys = @import("../../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../../platform/keybinding/common/keybindingsRegistry.zig");

const active: Expr = .{ .Defined = "isMergeEditor" };

fn action(comptime operation: editor.IMergeEditor.Action, comptime id: []const u8, title: []const u8, comptime key: u32) actions.Action2 {
    const navigation = operation == .next or operation == .previous;
    return .{
        .command = .{
            .id = id,
            .title = title,
            .category = "Merge Editor",
            .icon = if (navigation) if (operation == .next) "arrow-down" else "arrow-up" else null,
            .precondition = &active,
        },
        .f1 = true,
        .menus = if (navigation) &.{.{
            .id = actions.menu_ids.EditorTitle,
            .when = &active,
            .group = "navigation",
            .order = if (operation == .next) 3 else 2,
        }} else &.{},
        .keybindings = &.{.{
            .id = id,
            // Alt+1/2 otherwise select the first two editor tabs.
            .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib) + 1,
            .when = &active,
            .bindings = .{ .primary = key },
        }},
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const editors = try accessor.get(editor_service.editor_service_id);
                const pane = editors.activeEditorPane() orelse return;
                const merge = pane.merge_editor orelse return;
                try merge.run(merge.context, operation);
            }
        }.run,
    };
}

pub const editor_actions = [_]actions.Action2{
    action(.next, "merge.goToNextUnhandledConflict", "Go to Next Unhandled Conflict", @backingInt(keys.KeyCode.F8)),
    action(.previous, "merge.goToPreviousUnhandledConflict", "Go to Previous Unhandled Conflict", @backingInt(keys.KeyCode.F7)),
    action(.toggle_input1, "merge.toggleActiveConflictInput1", "Toggle Current Conflict from Left", keys.KeyMod.Alt | @backingInt(keys.KeyCode.Digit1)),
    action(.toggle_input2, "merge.toggleActiveConflictInput2", "Toggle Current Conflict from Right", keys.KeyMod.Alt | @backingInt(keys.KeyCode.Digit2)),
};
