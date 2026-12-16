// Port of terminalEditor.ts layout and terminal attachment to an editor pane.
// The terminal renderer mounts styled runs in the editor container.

const std = @import("std");
const ui = @import("ui");
const TerminalInstance = @import("./terminalInstance.zig").TerminalInstance;
const renderer = @import("./terminalRenderer.zig");

pub fn layout(instance: *TerminalInstance, width: usize, height: usize) void {
    if (width == 0 or height == 0) return;
    instance.layout(@intCast(@min(width, std.math.maxInt(u16))), @intCast(@min(height, std.math.maxInt(u16))));
}

pub fn cursorCell(instance: *const TerminalInstance, rect: ui.Rect) ?renderer.Cursor {
    return renderer.cursorCell(&instance.emulator, rect);
}

const pane = @import("../../../browser/parts/editor/editorPane.zig");
const Opening = @import("../../../services/editor/browser/editorService.zig").EditorOpening;
const Input = @import("terminalEditorInput.zig").TerminalEditorInput;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const Cell = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").Cell;

pub fn descriptor(opening: *Opening) @import("../../../browser/parts/editor/editorPaneRegistry.zig").Descriptor {
    return .{ .id = Input.editor_id, .input_type_id = Input.ID, .context = opening, .create = createTab };
}

fn createTab(context: *anyopaque, base: *EditorInput, _: @import("../../../browser/parts/editor/editorPaneRegistry.zig").PanePlacement) !*pane.Tab {
    const opening: *Opening = @ptrCast(@alignCast(context));
    const input = Input.get(base) orelse return error.InvalidEditorInput;
    const tab = try pane.Tab.initRegisteredPane(opening.view_factory, opening.allocator, opening.io, base, 1, 1, input.resource, false, null);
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
        .cursor = cursorControl,
        .release_input = releaseInput,
    };
    return tab;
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
    window.pointer = .text;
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
}

fn cursorControl(context: *anyopaque, width: usize, height: usize) ?Cell {
    const cursor = cursorCell(@ptrCast(@alignCast(context)), ui.Rect.fromFloats(0, 0, @floatFromInt(width), @floatFromInt(height))) orelse return null;
    return .{ .row = cursor.row, .col = cursor.col };
}
