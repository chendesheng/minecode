// Port of src/vs/workbench/browser/parts/editor/media/modalEditorPart.css.
// One row replaces the 32px title grid. The containing block is the window,
// so absolute positioning implements fixed positioning. The UI painter dims
// cells for the translucent backdrop. Shadows and CSS transitions are omitted.
const ui = @import("ui");

pub const base: u16 = 0x0200;
pub const Class = enum(u16) {
    modal_editor_header = base,
    modal_editor_title,
    modal_editor_action_container,
    monaco_modal_editor_block,
};

pub const styles = [_]ui.Style{
    .{
        .position = .absolute,
        .height = .{ .cells = 1 },
        .display = .flex,
        .align_items = .center,
        .padding = .{ .left = 2 },
        .gap = .{ .column = 1 },
        .overflow = .hidden,
        .white_space = .pre,
    },
    .{
        .flex_grow = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .bold = true,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
    },
    .{
        .flex_shrink = 0,
        .width = .{ .cells = 9 },
        .height = .{ .cells = 1 },
        .pointer = .pointer,
        .white_space = .pre,
    },
    .{
        .position = .absolute,
        .top = .{ .cells = 0 },
        .left = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
        .z_index = 2540,
    },
};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
