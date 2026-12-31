// Port of `src/vs/base/browser/ui/keybindingLabel/keybindingLabel.css`.
// One row of centered keys with cell padding and a flex gap in place of
// pixel margins and first/last-child selectors. The terminal omits font
// sizing, borders, shadows and rounding. GUI keys retain the corner radius.
const ui = @import("ui");

pub const base: u16 = 0x0350;
pub const Class = enum(u16) {
    monaco_keybinding = base,
    monaco_keybinding_key,
    monaco_keybinding_key_separator,
    monaco_keybinding_key_chord_separator,
};

const styles = [_]ui.Style{
    .{
        .display = .flex,
        .align_items = .center,
        .flex_shrink = 0,
        .gap = .{ .column = 1 },
    },
    .{
        .display = .block,
        .flex_shrink = 0,
        .height = .{ .cells = 1 },
        .padding = .{ .left = 1, .right = 1 },
        .white_space = .pre,
        .text_align = .center,
        .border_radius = ui.CornerRadiiDecl.all(3.0),
    },
    .{ .display = .block, .flex_shrink = 0, .white_space = .pre },
    .{ .display = .block, .flex_shrink = 0, .white_space = .pre, .width = .{ .cells = 1 } },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
