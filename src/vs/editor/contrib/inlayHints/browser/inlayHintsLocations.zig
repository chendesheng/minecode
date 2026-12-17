// Port of `src/vs/editor/contrib/inlayHints/browser/inlayHintsLocations.ts`.
// The mounted terminal view supplies cell coordinates for the anchor.
// Menu payloads outlive their hint decorations and are copied into the menu.
const std = @import("std");
const languages = @import("../../../common/languages.zig");
const EditorMod = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = EditorMod.Editor;
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const navigation = @import("../../gotoSymbol/browser/goToCommands.zig");
const resolver = @import("../../../common/services/resolverService.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const editor_service = @import("../../../browser/services/codeEditorService.zig");
const Part = @import("inlayHints.zig").RenderedInlayHintLabelPart;

pub fn goToDefinitionWithLocation(accessor: ServicesAccessor, editor: *Editor, location: languages.Location, side: bool) !void {
    const host = try accessor.get(navigation.SymbolNavigationActionHost.service_id);
    try host.runAtLocation(editor, definitionAction(editor, side), (try accessor.get(resolver.text_model_service_id)).*, location, location.range.getStartPosition());
}

pub fn definitionAction(editor: *Editor, side: bool) navigation.ActionDescriptor {
    var action = navigation.definition;
    action.mute_message = true;
    action.open_to_side = side;
    action.open_in_peek = !side and editor.contribution_options.definition_link_opens_in_peek and !editor.in_reference_search_editor;
    return action;
}

const Context = struct {
    editor: *Editor,
    editors: *const editor_service.ICodeEditorService,
    navigation_host: *navigation.SymbolNavigationActionHost,
    models: resolver.ITextModelService,
    location: languages.Location,
    anchor: @import("../../../common/core/position.zig").Position,

    fn run(self: *Context, id: []const u8) !void {
        const delegate = navigation.find(id) orelse return;
        // The popup outlives its provider result and may survive tab closure.
        if (Editor.fromInterface(self.editors.getActiveCodeEditor()) != self.editor) return;
        try self.navigation_host.runAtLocation(self.editor, delegate.*, self.models, self.location, self.anchor);
    }
};

pub fn showGoToContextMenu(accessor: ServicesAccessor, editor: *Editor, part: *const Part, x: usize, y: usize) !void {
    if (part.index >= part.item.hint.label.len) return;
    const label = part.item.hint.label[part.index];
    const location = label.location orelse return;
    const menus = try accessor.get(@import("../../../../platform/actions/common/menuService.zig").menu_service_id);
    const context_menu = try accessor.get(@import("../../../../platform/contextview/browser/contextMenuService.zig").context_menu_service_id);
    const Menu = @import("../../../../platform/contextview/browser/contextMenuHandler.zig").Menu;
    const menu = try Menu.init(editor.allocator, Context{
        .editor = editor,
        .editors = try accessor.get(editor_service.code_editor_service_id),
        .navigation_host = try accessor.get(navigation.SymbolNavigationActionHost.service_id),
        .models = (try accessor.get(resolver.text_model_service_id)).*,
        .location = location,
        .anchor = part.item.anchor.range.getStartPosition(),
    }, Context.run);
    errdefer menu.deinit();
    const arena = menu.arena.allocator();
    const ctx = menu.getActionsContext(Context).?;
    ctx.location.uri = try arena.dupe(u8, location.uri);
    const entries = menus.registry.getMenuItems(actions.menu_ids.EditorContext);
    for (navigation.actions) |delegate| {
        for (entries) |entry| {
            if (entry != .command or !std.mem.eql(u8, entry.command.command.id, delegate.id)) continue;
            try menu.add(delegate.id, .{ .label = delegate.label });
            break;
        }
    }
    if (label.command) |command| {
        const CommandAction = struct {
            commands: languages.CommandHost,
            command: languages.Command,
            pub fn run(self: *@This()) !void {
                try self.commands.execute(self.commands.context, self.command);
            }
        };
        const payload = languages.Command{
            .id = try arena.dupe(u8, command.id),
            .title = try arena.dupe(u8, command.title),
            .arguments = if (command.arguments) |args| try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.json.Stringify.valueAlloc(arena, args, .{}), .{}) else null,
        };
        try menu.separator();
        try menu.addAction(payload.id, payload.title, null, CommandAction{
            .command = payload,
            .commands = (try accessor.get(languages.provider_command_host_id)).*,
        });
    }
    try context_menu.showContextMenu(menu, .{ .x = x, .y = y, .opening_press = true });
}

pub fn applyTextEdits(editor: *EditorMod.Editor, edits: []const languages.TextEdit) !void {
    if (edits.len == 0 or editor.isReadOnly()) return;
    const converted = try editor.allocator.alloc(EditorMod.TextEdit, edits.len);
    defer editor.allocator.free(converted);
    for (edits, converted) |edit, *target| target.* = .{ .range = edit.range, .text = edit.text };
    try editor.applyTextEdits(converted, &.{});
}
