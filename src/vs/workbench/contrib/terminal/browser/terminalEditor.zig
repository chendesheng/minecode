// Port of terminalEditor.ts layout and terminal attachment to an editor pane.
// The terminal renderer mounts styled runs in the editor container.
// The focused instance supplies a block caret relative to that same node.

const std = @import("std");
const ui = @import("ui");
const TerminalInstance = @import("./terminalInstance.zig").TerminalInstance;
const renderer = @import("./terminalRenderer.zig");

pub fn layout(instance: *TerminalInstance, width: usize, height: usize) void {
    if (width == 0 or height == 0) return;
    instance.layout(@intCast(@min(width, std.math.maxInt(u16))), @intCast(@min(height, std.math.maxInt(u16))));
}

const pane = @import("../../../browser/parts/editor/editorPane.zig");
const Opening = @import("../../../services/editor/browser/editorService.zig").EditorOpening;
const Input = @import("terminalEditorInput.zig").TerminalEditorInput;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

const TerminalActionServices = @import("terminalActions.zig").TerminalActionServices;
const menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
pub const PaneFactory = struct {
    opening: *Opening,
    actions: *TerminalActionServices,

    pub fn descriptor(self: *PaneFactory) @import("../../../browser/parts/editor/editorPaneRegistry.zig").Descriptor {
        return .{ .id = Input.editor_id, .input_type_id = Input.ID, .context = self, .create = createTab };
    }
};

fn showProfiles(context: *anyopaque, group_id: @import("../../../common/editor.zig").GroupIdentifier, menu: menus.IContextMenuService, anchor: menus.Anchor) !void {
    const actions: *TerminalActionServices = @ptrCast(@alignCast(context));
    try actions.showMenu(.{ .profiles = group_id }, menu, anchor);
}

fn createTab(context: *anyopaque, base: *EditorInput, _: @import("../../../browser/parts/editor/editorPaneRegistry.zig").PanePlacement) !*pane.Tab {
    const factory: *PaneFactory = @ptrCast(@alignCast(context));
    const opening = factory.opening;
    const input = Input.get(base) orelse return error.InvalidEditorInput;
    const tab = try pane.Tab.initRegisteredPane(opening.view_factory, opening.allocator, opening.io, base, 1, 1, input.resource, false, null);
    tab.title_dropdown = .{
        .action_id = @import("../common/terminal.zig").TerminalCommandId.editor_same_group,
        .context = factory.actions,
        .show = showProfiles,
    };
    tab.terminal_control = .{
        .instance = input.instance,
        .listener = .{
            .context = input.instance,
            .key_down = onKey,
            .mouse_down = onMouse,
            .mouse_up = onMouse,
            .mouse_move = onMouse,
            .wheel = onMouse,
            .click = onMouse,
            .dblclick = onMouse,
        },
        .render = renderControl,
        .layout = layoutControl,
        .release_input = releaseInput,
    };
    input.menu_actions = factory.actions;
    input.instance.context_menu = .{ .context = input, .show = onContextMenu };
    return tab;
}

fn contextClick(event: *const ui.MouseEvent) bool {
    if (event.kind != .down) return false;
    return event.button == .right or (event.button == .left and @import("builtin").os.tag == .macos and event.mods.ctrl);
}

fn onContextMenu(context: ?*anyopaque, event: *const ui.MouseEvent) bool {
    const input: *Input = @ptrCast(@alignCast(context orelse return false));
    const actions = input.menu_actions orelse return false;
    actions.showMenu(.{ .editor_instance = input.instance.id }, actions.menus, .mouse(event)) catch return false;
    return true;
}

fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
    if (event.default_prevented) return;
    const instance: *TerminalInstance = @ptrCast(@alignCast(context.?));
    if (!instance.handleKey(event)) return;
    event.preventDefault();
    event.stopPropagation();
}

// terminalEditor.ts _registerListeners. The retained instance element
// survives renderer updates and is detached before the input is released.
fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
    if (event.default_prevented) return;
    const instance: *TerminalInstance = @ptrCast(@alignCast(context.?));
    const element = event.current_target orelse return;
    const window = element.ownerDocument().defaultView() orelse return;
    window.pointer = renderer.pointerFor(&instance.emulator);
    if (contextClick(event) and (event.mods.shift or !instance.emulator.mouseReporting())) {
        if (instance.context_menu) |menu| if (menu.show(menu.context, event)) {
            event.preventDefault();
            event.stopPropagation();
            return;
        };
    }
    event.preventDefault();
    event.stopPropagation();
    instance.handleMouseEvent(element.boundingRect(), event);
}

fn releaseInput(input: *EditorInput) void {
    Input.get(input).?.deinit();
}

fn layoutControl(context: *anyopaque, width: usize, height: usize) void {
    layout(@ptrCast(@alignCast(context)), width, height);
}

fn renderControl(context: *anyopaque, parent: *ui.Node, width: usize, height: usize) !void {
    const instance: *TerminalInstance = @ptrCast(@alignCast(context));
    layout(instance, width, height);
    parent.clearChildren();
    try renderer.render(&instance.emulator, parent, 0, 0, width, height);
    renderer.publishCursor(&instance.emulator, parent, 0, 0, width, height);
}
