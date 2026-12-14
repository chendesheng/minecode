// Port of the content mouse menu in `src/vs/editor/contrib/contextmenu/browser/contextmenu.ts`.
// Terminal views supply a hit-tested model position and a cell anchor.
const std = @import("std");
const editor_browser = @import("../../../browser/editorBrowser.zig");
const Range = @import("../../../common/core/range.zig").Range;
const menus = @import("../../../../platform/actions/common/menuService.zig");
const menu_ids = @import("../../../../platform/actions/common/actions.zig").menu_ids;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const popup = @import("../../../../platform/contextview/browser/contextMenuService.zig");

const EditorContext = struct {
    editor: editor_browser.ICodeEditor,
    parent: contextkey.IContext,
    controller: *ContextMenuController,
    modified: ?bool,
    embedded: bool,

    fn value(ptr: *anyopaque, key: []const u8) contextkey.ContextKeyValue {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        if (std.mem.eql(u8, key, "isInDiffEditor")) return .{ .boolean = self.modified != null };
        if (std.mem.eql(u8, key, "isInDiffRightEditor")) return .{ .boolean = self.modified orelse false };
        if (std.mem.eql(u8, key, "isEmbeddedDiffEditor")) return .{ .boolean = self.embedded };
        return self.editor.getContextKeyValue(key) orelse self.parent.getValue(key);
    }
};

const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

pub const ContextMenuController = struct {
    pub const ID = "editor.contrib.contextmenu";
    editor: *Editor,
    mouse: usize,
    open: ?popup.IContextMenuService = null,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor, .mouse = try editor.on_did_mouse_event.listen(self, onMouse) };
        return self;
    }

    fn onMouse(e: editor_browser.EditorMouseEvent, self: *@This()) !void {
        if (e.event.kind == .wheel) {
            if (self.open) |service| service.hideContextMenu();
            return;
        }
        if (e.event.kind != .down or e.event.button != .right or !self.editor.hasModel()) return;
        const target = e.target;
        if (target.type != .content_text and target.type != .content_empty and target.type != .textarea) return;
        if (target.detail) |detail| {
            if (detail == .content_text and detail.content_text.injected_text != null) return;
        }
        const view = ViewBinding.currentView(self.editor) orelse return;
        view.focusEditor();
        const editor = self.editor.interface();
        if (target.position) |position| {
            const selections = try editor.getSelections();
            defer editor.allocator.free(selections);
            for (selections) |s| {
                const range = Range.init(s.startLineNumber, s.startColumn, s.endLineNumber, s.endColumn);
                if (range.containsPosition(&position)) break;
            } else try editor.setPosition(position);
        }

        if (!self.editor.contribution_options.contextmenu) return;
        e.event.preventDefault();
        e.event.stopPropagation();
        const surface = view.surfaceContext();
        try self.showContextMenu(.{ .x = surface.x + e.event.x, .y = surface.y + e.event.y, .opening_press = true });
    }

    pub fn showContextMenu(self: *@This(), anchor: ?popup.Anchor) !void {
        if (!self.editor.contribution_options.contextmenu or !self.editor.hasModel()) return;
        const services = self.editor.contribution_services orelse return;
        const point = anchor orelse blk: {
            const view = ViewBinding.currentView(self.editor) orelse return;
            self.editor.ensureCursorVisible();
            const cell = view.cellForModelPosition(self.editor.modelCursorPosition()) orelse return;
            const surface = view.surfaceContext();
            break :blk popup.Anchor{ .x = surface.x + cell.col, .y = surface.y + cell.row + 1 };
        };
        try services.invokeFunction(show, .{ self, point });
    }

    fn show(accessor: Accessor, self: *ContextMenuController, anchor: popup.Anchor) !void {
        const editor = self.editor.interface();
        const diff = if (self.editor.in_diff_editor) (self.editor.code_editor_service orelse return).getFocusedDiffEditor() else null;
        const service = accessor.get(menus.menu_service_id) catch return;
        const context_keys = accessor.get(contextkey.context_key_service_id) catch return;
        const context_menu = accessor.get(popup.context_menu_service_id) catch return;
        const scope: EditorContext = .{
            .editor = editor,
            .parent = context_keys.getContext(),
            .controller = self,
            .modified = if (diff) |d| editor_browser.ICodeEditor.same(d.getModifiedEditor(), editor) else null,
            .embedded = if (diff) |d| d.is_embedded else false,
        };
        const model = editor.getModel() orelse return;
        const menu = try popup.Menu.init(editor.allocator, scope, struct {
            fn run(_: *EditorContext, _: []const u8) !void {} // Registered menu actions execute their own commands.
        }.run);
        errdefer menu.deinit();
        const context: contextkey.IContext = .{ .context = menu.getActionsContext(EditorContext).?, .get_value = EditorContext.value };
        const uri = try std.fmt.allocPrint(menu.arena.allocator(), "{f}", .{model.uri()});
        try menu.appendMenuActionsWithOptions(service, menu_ids.EditorContext, context, false, .{ .arg = uri });
        if (menu.items.items.len == 0) {
            menu.deinit();
            return;
        }

        if (self.open) |previous| previous.hideContextMenu();
        menu.on_hide = onHide;
        self.open = context_menu.*;
        errdefer self.open = null;
        try context_menu.showContextMenu(menu, anchor);
    }

    fn onHide(ctx: *anyopaque) void {
        const scope: *EditorContext = @ptrCast(@alignCast(ctx));
        scope.controller.open = null;
    }

    pub fn dispose(self: *@This()) void {
        if (self.open) |service| service.hideContextMenu();
        self.editor.on_did_mouse_event.unlisten(self.mouse);
        self.editor.allocator.destroy(self);
    }
};

const keys = @import("../../../../base/common/keyCodes.zig");
const text_input_focus = contextkey.Expr{ .Defined = "textInputFocus" };
pub const show_context_menu_action = blk: {
    const id = "editor.action.showContextMenu";
    var action = @import("../../../browser/editorExtensions.zig").EditorCommand.action(.{ .id = id, .title = "Show Editor Context Menu" }, false, showContextMenuAction);
    action.keybindings = &.{.{ .id = id, .weight = @backingInt(@import("../../../../platform/keybinding/common/keybindingsRegistry.zig").KeybindingWeight.EditorContrib), .when = &text_input_focus, .bindings = .{ .primary = keys.KeyMod.Shift | @backingInt(keys.KeyCode.F10) } }};
    break :blk action;
};

fn showContextMenuAction(editor: editor_browser.ICodeEditor) !void {
    if (editor.getContribution(ContextMenuController)) |controller| try controller.showContextMenu(null);
}
