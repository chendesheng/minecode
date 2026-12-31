// Port of the row structure and indent-guide rules in
// `src/vs/base/browser/ui/tree/media/tree.css`.
//
// Browser tree.css uses descendant selectors, ::before codicons, pixel
// indentation and z-index overlays. The terminal keeps the flex row/indent/
// twistie/contents structure; in GUI mode `.monaco-tl-indent > .indent-guide`
// renders continuous 1px left CSS borders matching upstream `tree.css`, while
// TUI mode falls back to box-drawing `│` cells.
const ui = @import("ui");

pub const base: u16 = 0x01d0;

pub const Class = enum(u16) {
    /// `.monaco-tl-row`
    monaco_tl_row = base,
    /// `.monaco-tl-twistie`
    monaco_tl_twistie,
    /// `.monaco-tl-contents`
    monaco_tl_contents,
    /// `.monaco-tl-indent`
    monaco_tl_indent,
    /// `.monaco-tl-indent > .indent-guide`
    indent_guide,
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
    .{ .position = .relative, .height = .{ .percent = 100 }, .flex_shrink = 0 },
    .{
        .position = .absolute,
        .top = .{ .px = 0 },
        .width = .{ .px = 1 },
        .height = .{ .percent = 100 },
        .border = .{ .left = 1 },
        .border_style = .single,
        .pointer_events = .none,
    },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
