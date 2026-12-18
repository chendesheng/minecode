// Port of the layout rules in
// src/vs/workbench/contrib/codeEditor/browser/find/simpleFindWidget.css.
//
// Terminal adaptations: the wrapper is one row at the top-right of the
// preview body instead of a pixel-positioned element with transitions.
// Hiding uses display:none (there is no CSS visibility transition), radii,
// shadows, outlines, fonts and pixel spacing are omitted, and the find input
// is the shared terminal InputBox. Theme colors (background, foreground,
// border, button hover) are applied inline from SimpleFindWidget.Theme.
const ui = @import("ui");

pub const base: u16 = 0x02b0;
pub const Class = enum(u16) {
    /// `.simple-find-part-wrapper`
    wrapper = base,
    /// `.simple-find-part`
    inner = base + 1,
    /// `.simple-find-part.visible`
    visible = base + 2,
    /// `.monaco-findInput` holder
    input_holder = base + 3,
    /// `.button`
    button = base + 4,
    /// `.button.disabled`
    disabled = base + 5,
    /// `.monaco-sash`
    sash = base + 6,
    /// `.monaco-sash` hover
    sash_hover = base + 7,
};

const styles = [_]ui.Style{
    .{
        // Uses the full preview body as a transparent hit-test-free overlay so
        // the bar stays at the right edge when the preview is resized.
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .display = .flex,
        .justify_content = .flex_end,
        .overflow = .hidden,
        .pointer_events = .none,
        .z_index = 10,
    },
    .{
        .display = .none,
        .position = .relative,
        .height = .{ .cells = 1 },
        .padding = .{ .left = 1, .right = 1 },
        .align_items = .center,
        .pointer_events = .auto,
        .white_space = .pre,
        .overflow = .hidden,
    },
    .{ .display = .flex },
    .{
        .position = .relative,
        .height = .{ .cells = 1 },
        .flex_grow = 1,
        .flex_shrink = 1,
        .flex_basis = .{ .cells = 0 },
        .overflow = .hidden,
        .white_space = .pre,
    },
    .{
        .width = .{ .cells = 1 },
        .height = .{ .cells = 1 },
        .flex_shrink = 0,
        .display = .flex,
        .justify_content = .center,
        .align_items = .center,
        .pointer = .pointer,
        .white_space = .pre,
    },
    .{ .pointer = .default, .dim = true },
    .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 1 },
        .height = .{ .cells = 1 },
        .pointer = .ew_resize,
    },
    .{ .background = null },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
