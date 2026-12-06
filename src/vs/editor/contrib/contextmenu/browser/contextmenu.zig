// Port of the content mouse menu in `src/vs/editor/contrib/contextmenu/browser/contextmenu.ts`.
// Terminal diff panes supply a hit-tested model position and a cell anchor.
const std = @import("std");
const editor_browser = @import("../../../browser/editorBrowser.zig");
const Range = @import("../../../common/core/range.zig").Range;
const menus = @import("../../../../platform/actions/common/menuService.zig");
const menu_ids = @import("../../../../platform/actions/common/actions.zig").menu_ids;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const popup = @import("../../../../platform/contextview/browser/contextMenuService.zig");

const DiffEditorContext = struct {
    editor: editor_browser.ICodeEditor,
    parent: contextkey.IContext,
    modified: bool,
    embedded: bool,

    fn value(ptr: *anyopaque, key: []const u8) contextkey.ContextKeyValue {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (std.mem.eql(u8, key, "isInDiffEditor")) return .{ .boolean = true };
        if (std.mem.eql(u8, key, "isInDiffRightEditor")) return .{ .boolean = self.modified };
        if (std.mem.eql(u8, key, "isEmbeddedDiffEditor")) return .{ .boolean = self.embedded };
        return self.editor.getContextKeyValue(key) orelse self.parent.getValue(key);
    }
};

pub fn showDiffEditorMenu(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, code_editor: *@import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor, target: editor_browser.MouseTarget, anchor: popup.Anchor) !bool {
    if (target.type != .content_text and target.type != .content_empty) return false;
    if (target.detail) |detail| {
        if (detail == .content_text and detail.content_text.injected_text != null) return false;
    }
    const editors = code_editor.code_editor_service orelse return false;
    const diff = editors.getFocusedDiffEditor() orelse return false;
    const editor = code_editor.interface();
    const service = accessor.get(menus.menu_service_id) catch return false;
    const keys = accessor.get(contextkey.context_key_service_id) catch return false;
    const context_menu = accessor.get(popup.context_menu_service_id) catch return false;
    const scope: DiffEditorContext = .{
        .editor = editor,
        .parent = keys.getContext(),
        .modified = editor_browser.ICodeEditor.same(diff.getModifiedEditor(), editor),
        .embedded = diff.is_embedded,
    };
    const model = editor.getModel() orelse return false;
    if (target.position) |position| {
        const selections = try editor.getSelections();
        defer editor.allocator.free(selections);
        for (selections) |s| {
            const range = Range.init(s.startLineNumber, s.startColumn, s.endLineNumber, s.endColumn);
            if (range.containsPosition(&position)) break;
        } else try editor.setPosition(position);
    }
    const enabled = scope.parent.getValue("config.editor.contextmenu");
    if (enabled == .boolean and !enabled.boolean) return true;
    const menu = try popup.Menu.init(editor.allocator, scope, struct {
        fn run(_: *DiffEditorContext, _: []const u8) !void {} // Registered menu actions execute their own commands.
    }.run);
    errdefer menu.deinit();
    const context: contextkey.IContext = .{ .context = menu.getActionsContext(DiffEditorContext).?, .get_value = DiffEditorContext.value };
    const uri = try std.fmt.allocPrint(menu.arena.allocator(), "{f}", .{model.uri()});
    try menu.appendMenuActionsWithOptions(service, menu_ids.EditorContext, context, false, .{ .arg = uri });
    if (menu.items.items.len == 0) {
        menu.deinit();
        return true;
    }
    try context_menu.showContextMenu(menu, anchor);
    return true;
}
