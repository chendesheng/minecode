// Port of `src/vs/workbench/contrib/files/browser/media/explorerviewlet.css`.
//
// The browser file styles 22px list rows and uses descendant selectors,
// opacity, ellipsis and padding. Terminal rows are one cell; this sheet keeps
// the structural declarations (flex row, clipping, indent/icon/twistie widths)
// plus the label's text-overflow ellipsis. It omits selectors, pixel metrics
// and opacity. Themed colors stay inline in the Explorer renderer.
const ui = @import("ui");

pub const base: u16 = 0x01a0;

pub const Class = enum(u16) {
    /// `.explorer-folders-view`
    explorer_folders_view = base,
    /// `.explorer-item`
    explorer_item,
    /// `.explorer-item.cut`
    cut,
    /// `.explorer-item.nonexistent-root`
    nonexistent_root,
    /// `.explorer-item.explorer-item-edited`
    edited,
    /// `.explorer-item.highlight-badge`
    highlight_badge,
    /// `.explorer-item .label-name`
    label_name,
    /// `.explorer-item .monaco-icon-label`
    icon_label,
    /// `.explorer-item .monaco-tl-twistie`
    twistie,
    /// `.explorer-item .monaco-icon-name-container`
    icon_name_container,
    /// `.explorer-item .monaco-count-badge`
    count_badge,
};

const styles = [_]ui.Style{
    .{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } },
    .{
        .display = .flex,
        .flex_direction = .row,
        .align_items = .center,
        .flex_wrap = .nowrap,
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .white_space = .pre,
    },
    // Browser `opacity: 0.5`; the terminal dim attribute is the closest cell
    // attribute.
    .{ .dim = true },
    .{ .dim = true },
    .{ .flex_shrink = 0 },
    .{ .display = .flex, .align_items = .center },
    .{ .flex_grow = 1, .min_width = .{ .cells = 0 }, .overflow = .hidden, .white_space = .pre, .text_overflow = .ellipsis },
    .{ .display = .flex, .align_items = .center, .min_width = .{ .cells = 0 }, .overflow = .hidden },
    .{ .width = .{ .cells = 1 }, .flex_shrink = 0, .text_align = .center, .white_space = .pre },
    .{ .display = .flex, .min_width = .{ .cells = 0 }, .overflow = .hidden, .white_space = .pre },
    .{ .flex_shrink = 0, .padding = .{ .left = 1 } },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
