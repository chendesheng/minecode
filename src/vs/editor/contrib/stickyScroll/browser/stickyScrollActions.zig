// Port of the action metadata in
// `src/vs/editor/contrib/stickyScroll/browser/stickyScrollActions.ts`.
//
// Portable actions resolve the registered editor contribution. The metadata
// for the focused-widget commands is registered alongside toggle and focus;
// focused-widget keys are handled by the sticky widget
// itself (Up/Down/Enter/Escape), matching the upstream keybindings.

const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const editorExtensions = @import("../../../browser/editorExtensions.zig");

pub const Metadata = struct {
    id: []const u8,
    label: []const u8,
    description: []const u8,
    precondition: ?[]const u8 = null,
};

pub const toggle_sticky_scroll = Metadata{
    .id = "editor.action.toggleStickyScroll",
    .label = "Toggle Editor Sticky Scroll",
    .description = "Toggle/enable the editor sticky scroll which shows the nested scopes at the top of the viewport",
};

pub const focus_sticky_scroll = Metadata{
    .id = "editor.action.focusStickyScroll",
    .label = "Focus Editor Sticky Scroll",
    .description = "Focus the editor sticky scroll lines",
    .precondition = "config.editor.stickyScroll.enabled && editorStickyScrollVisible",
};

pub const select_next_sticky_scroll_line = Metadata{
    .id = "editor.action.selectNextStickyScrollLine",
    .label = "Select the next editor sticky scroll line",
    .description = "Select the next editor sticky scroll line",
    .precondition = "stickyScrollFocused",
};

pub const select_previous_sticky_scroll_line = Metadata{
    .id = "editor.action.selectPreviousStickyScrollLine",
    .label = "Select the previous editor sticky scroll line",
    .description = "Select the previous editor sticky scroll line",
    .precondition = "stickyScrollFocused",
};

pub const go_to_sticky_scroll_line = Metadata{
    .id = "editor.action.goToFocusedStickyScrollLine",
    .label = "Go to the focused sticky scroll line",
    .description = "Go to the focused sticky scroll line",
    .precondition = "stickyScrollFocused",
};

pub const select_editor = Metadata{
    .id = "editor.action.selectEditor",
    .label = "Select Editor",
    .description = "Return focus to the editor",
    .precondition = "stickyScrollFocused",
};

/// Terminal-facing action records for a future `EditorActionRegistry` wiring.
pub fn action(
    metadata: Metadata,
    context: *anyopaque,
    runFn: *const fn (context: *anyopaque) anyerror!void,
) editorExtensions.EditorAction {
    return editorExtensions.EditorAction.init(.{
        .id = metadata.id,
        .label = metadata.label,
        .description = metadata.description,
        .precondition = metadata.precondition,
        .context = context,
        .run = runFn,
    });
}

const std = @import("std");
const testing = std.testing;

test "sticky scroll action ids stay upstream-shaped" {
    try testing.expectEqualStrings("editor.action.toggleStickyScroll", toggle_sticky_scroll.id);
    try testing.expectEqualStrings("editor.action.focusStickyScroll", focus_sticky_scroll.id);
    try testing.expectEqualStrings("editor.action.selectNextStickyScrollLine", select_next_sticky_scroll_line.id);
    try testing.expectEqualStrings("editor.action.selectPreviousStickyScrollLine", select_previous_sticky_scroll_line.id);
    try testing.expectEqualStrings("editor.action.goToFocusedStickyScrollLine", go_to_sticky_scroll_line.id);
    try testing.expectEqualStrings("editor.action.selectEditor", select_editor.id);
}

const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const platform_actions = @import("../../../../platform/actions/common/actions.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const StickyScrollController = @import("stickyScrollController.zig").StickyScrollController;

pub const editor_actions = [_]platform_actions.Action2{
    .{
        .command = .{ .id = toggle_sticky_scroll.id, .title = toggle_sticky_scroll.label, .category = "View", .toggled = &sticky_enabled },
        .f1 = true,
        .menus = &.{
            .{ .id = platform_actions.menu_ids.MenubarAppearanceMenu, .group = "4_editor", .order = 3 },
            .{ .id = platform_actions.menu_ids.StickyScrollContext },
        },
        .context = @constCast(&{}),
        .run_fn = toggleAction,
    },
    EditorCommand.action(.{ .id = focus_sticky_scroll.id, .title = focus_sticky_scroll.label, .category = "View" }, false, focusAction),
    focusedAction(select_next_sticky_scroll_line, StickyScrollController.focusNext),
    focusedAction(select_previous_sticky_scroll_line, StickyScrollController.focusPrevious),
    focusedAction(go_to_sticky_scroll_line, StickyScrollController.goToFocused),
    focusedAction(select_editor, StickyScrollController.selectEditor),
};

const sticky_enabled = @import("../../../../platform/contextkey/common/contextkey.zig").Expr{ .Equals = .{ .key = "config.editor.stickyScroll.enabled", .value = .{ .boolean = true } } };

fn toggleAction(_: *anyopaque, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
    const editors = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
    const editor = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor() orelse return;
    const config = try accessor.get(@import("../../../../platform/configuration/common/configuration.zig").configuration_service_id);
    const key = "editor.stickyScroll.enabled";
    const controller = editor.getContribution(StickyScrollController);
    const focused = if (controller) |sticky| sticky.isFocused() else false;
    try config.requestUpdateValue(key, .{ .bool = !config.getBool(key, true) }, .USER);
    if (focused) controller.?.selectEditor();
}

fn focusAction(editor: ICodeEditor) !void {
    if (editor.getContribution(StickyScrollController)) |controller| controller.focus();
}

fn focusedAction(comptime metadata: Metadata, comptime operation: fn (*StickyScrollController) void) platform_actions.Action2 {
    var descriptor = EditorCommand.action(.{ .id = metadata.id, .title = metadata.label }, false, struct {
        fn run(editor: ICodeEditor) !void {
            if (editor.getContribution(StickyScrollController)) |controller| {
                if (controller.isFocused()) operation(controller);
            }
        }
    }.run);
    descriptor.f1 = false;
    return descriptor;
}
