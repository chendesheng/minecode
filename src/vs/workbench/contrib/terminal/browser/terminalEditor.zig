// Port of terminalEditor.ts layout and terminal attachment to an editor pane.
// The terminal renderer replaces the xterm DOM container.

const std = @import("std");
const ui = @import("ui");
const TerminalInstance = @import("./terminalInstance.zig").TerminalInstance;
const renderer = @import("./terminalRenderer.zig");

pub fn layout(instance: *TerminalInstance, width: usize, height: usize) void {
    if (width == 0 or height == 0) return;
    instance.layout(@intCast(@min(width, std.math.maxInt(u16))), @intCast(@min(height, std.math.maxInt(u16))));
}

pub fn paint(instance: *TerminalInstance, grid: *ui.CellGrid, rect: ui.Rect) !void {
    layout(instance, ui.cell.snap(rect.w), ui.cell.snap(rect.h));
    try renderer.paint(&instance.emulator, grid, rect);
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
    tab.terminal_control = .{ .instance = input.instance, .paint = paintControl, .layout = layoutControl, .cursor = cursorControl, .release_input = releaseInput };
    return tab;
}

fn releaseInput(input: *EditorInput) void {
    Input.get(input).?.deinit();
}

fn layoutControl(context: *anyopaque, width: usize, height: usize) void {
    layout(@ptrCast(@alignCast(context)), width, height);
}

fn paintControl(context: *anyopaque, frame: *ui.Frame, x: usize, y: usize, width: usize, height: usize) !void {
    try paint(@ptrCast(@alignCast(context)), &frame.next, .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .w = @floatFromInt(width), .h = @floatFromInt(height) });
}

fn cursorControl(context: *anyopaque, width: usize, height: usize) ?Cell {
    const cursor = cursorCell(@ptrCast(@alignCast(context)), .{ .w = @floatFromInt(width), .h = @floatFromInt(height) }) orelse return null;
    return .{ .row = cursor.row, .col = cursor.col };
}
