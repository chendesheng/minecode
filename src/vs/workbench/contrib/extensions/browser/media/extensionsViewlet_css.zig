// Port of the list-row rules in
// `src/vs/workbench/contrib/extensions/browser/media/extensionsViewlet.css`
// and `extension.css`.
//
// Browser rows are pixel-sized and use descendant selectors, opacity,
// ellipsis and pixel padding. Terminal extension rows are three cells high;
// this sheet keeps the flex column/header/footer structure and clipping.
// Theme colors stay inline in the list renderer. Pixel metrics, hover
// transitions, codicon fonts and selector matching are omitted.
const ui = @import("ui");

pub const base: u16 = 0x01b0;

pub const Class = enum(u16) {
    /// `.extension-list-item`
    extension_list_item = base,
    /// `.extension-list-item > .icon-container`
    icon_container,
    /// `.extension-list-item > .details`
    details,
    /// `.details > .header-container`
    header_container,
    /// `.header-container > .header`
    header,
    /// `.header > .name`
    name,
    /// `.header > .install-count`
    install_count,
    /// `.header > .ratings`
    ratings,
    /// `.details > .description`
    description,
    /// `.details > .footer`
    footer,
    /// `.footer > .action`
    action,
};

const styles = [_]ui.Style{
    .{
        .display = .flex,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
        .white_space = .pre,
    },
    .{ .display = .flex, .align_items = .center, .flex_shrink = 0 },
    .{
        .display = .flex,
        .flex_direction = .column,
        .flex_grow = 1,
        .min_width = .{ .cells = 0 },
        .overflow = .hidden,
        .white_space = .pre,
    },
    .{ .display = .flex, .height = .{ .cells = 1 }, .overflow = .hidden },
    .{
        .display = .flex,
        .align_items = .center,
        .flex_grow = 1,
        .min_width = .{ .cells = 0 },
        .overflow = .hidden,
        .white_space = .pre,
    },
    .{ .bold = true, .white_space = .pre, .min_width = .{ .cells = 0 }, .overflow = .hidden },
    .{ .flex_shrink = 0, .padding = .{ .left = 1 }, .white_space = .pre },
    .{ .flex_shrink = 0, .text_align = .right, .padding = .{ .left = 1 }, .white_space = .pre },
    .{ .white_space = .pre, .overflow = .hidden },
    .{ .display = .flex, .height = .{ .cells = 1 }, .overflow = .hidden, .white_space = .pre },
    .{ .flex_shrink = 0, .text_align = .right, .pointer = .pointer },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
