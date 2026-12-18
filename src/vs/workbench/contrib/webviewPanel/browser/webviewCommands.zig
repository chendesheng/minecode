// Port of the find commands in
// `src/vs/workbench/contrib/webviewPanel/browser/webviewCommands.ts`.
//
// Terminal adaptation: the browser action resolves the active `WebviewInput`
// and calls showFind/hideFind/runFindAction on its webview. Minecode previews
// share the `Tab` pane for both dynamic webview panels and in-place custom
// editors, so the active pane forwards to the same preview find controller.
// The `webviewFindWidgetEnabled` context key is projected by the active
// preview host; `editorTextFocus` replaces the upstream text-editor focus
// key so Ctrl+F keeps opening the text editor's own find widget.
const actions_mod = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const editor_service = @import("../../../services/editor/common/editorService.zig");
const editor_pane = @import("../../../browser/parts/editor/editorPane.zig");
const webview = @import("../../webview/browser/webview.zig");

const enabled = contextkey.Expr{ .Defined = webview.KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_ENABLED };
const visible = contextkey.Expr{ .Defined = webview.KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_VISIBLE };
const focused = contextkey.Expr{ .Defined = webview.KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_FOCUSED };
const no_text_editor_focus = contextkey.Expr{ .Not = "editorTextFocus" };
const show_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &enabled, &no_text_editor_focus }) };
const hide_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &visible, &no_text_editor_focus }) };
const next_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &focused, &no_text_editor_focus }) };
const previous_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &focused, &no_text_editor_focus }) };

fn activeTab(accessor: ServicesAccessor) ?*editor_pane.Tab {
    const editors = accessor.get(editor_service.editor_service_id) catch return null;
    const pane = editors.activeEditorPane() orelse return null;
    return editor_pane.Tab.fromInterface(pane);
}

pub const show_find_id = "editor.action.webvieweditor.showFind";
pub const hide_find_id = "editor.action.webvieweditor.hideFind";
pub const find_next_id = "editor.action.webvieweditor.findNext";
pub const find_previous_id = "editor.action.webvieweditor.findPrevious";

pub const actions = [_]actions_mod.Action2{
    .{
        .command = .{
            .id = show_find_id,
            .title = "Show find",
        },
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const tab = activeTab(accessor) orelse return;
                tab.showWebviewFind();
            }
        }.run,
        .keybindings = &.{.{
            .id = show_find_id,
            .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
            .when = &show_when,
            .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyF) },
        }},
    },
    .{
        .command = .{
            .id = hide_find_id,
            .title = "Stop find",
        },
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const tab = activeTab(accessor) orelse return;
                tab.hideWebviewFind();
            }
        }.run,
        .keybindings = &.{.{
            .id = hide_find_id,
            .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
            .when = &hide_when,
            .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) },
        }},
    },
    .{
        .command = .{
            .id = find_next_id,
            .title = "Find next",
        },
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const tab = activeTab(accessor) orelse return;
                tab.runWebviewFind(false);
            }
        }.run,
        .keybindings = &.{.{
            .id = find_next_id,
            .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
            .when = &next_when,
            .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Enter) },
        }},
    },
    .{
        .command = .{
            .id = find_previous_id,
            .title = "Find previous",
        },
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const tab = activeTab(accessor) orelse return;
                tab.runWebviewFind(true);
            }
        }.run,
        .keybindings = &.{.{
            .id = find_previous_id,
            .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
            .when = &previous_when,
            .bindings = .{ .primary = key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Enter) },
        }},
    },
};
