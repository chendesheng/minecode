// Port of the row structure rules in
// `src/vs/base/browser/ui/tree/media/tree.css`.
//
// Browser tree.css uses descendant selectors, ::before codicons, pixel
// indentation and z-index overlays. The terminal keeps the flex row/twistie/
// contents structure; indentation and guide glyphs are rendered by the tree
// renderer because they are cell positions, not flexible browser boxes.
const ui = @import("ui");

pub const base: u16 = 0x01d0;

pub const Class = enum(u16) {
    /// `.monaco-tl-row`
    monaco_tl_row = base,
    /// `.monaco-tl-twistie`
    monaco_tl_twistie,
    /// `.monaco-tl-contents`
    monaco_tl_contents,
};

const styles = [_]ui.Style{
    .{
        .position = .relative,
        .display = .flex,
        .align_items = .center,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .white_space = .pre,
        .overflow = .hidden,
    },
    .{ .flex_shrink = 0, .width = .{ .cells = 1 }, .text_align = .center, .white_space = .pre },
    .{ .flex_grow = 1, .flex_shrink = 1, .min_width = .{ .cells = 0 }, .height = .{ .percent = 100 }, .white_space = .pre, .overflow = .hidden },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
