// Port of the quick-pick list rules in
// `src/vs/platform/quickinput/browser/media/quickInput.css`.
//
// The browser list row is 22px high with two text rows; terminal rows are one
// cell high, so the second row (detail) is laid out after the description on
// the same row. Pixel metrics become cells and the browser's opacity, border
// radius and shadows are omitted. Upstream's `text-overflow: ellipsis` on the
// label/meta runs is kept as the UI text ellipsis, so a clipped row ends in a
// trailing `…` instead of a hard cut. The flex structure follows upstream:
//
//   row > entry(> label > rows > row > icon + label/description/detail)
//       + separator + action bar
const ui = @import("ui");

pub const base: u16 = 0x01e0;

pub const Class = enum(u16) {
    entry = base,
    label,
    rows,
    row,
    icon,
    icon_label,
    keybinding,
    label_meta,
    separator,
    action_bar,
    action,
    checkbox,
    keycap,
    text,
    widget,
};

const styles = [_]ui.Style{
    // .quick-input-list-entry: flex, align-items center, height 100%, padding.
    .{
        .display = .flex,
        .align_items = .center,
        .height = .{ .percent = 100 },
        .overflow = .hidden,
        .padding = .{ .left = 1, .right = 1 },
    },
    // .quick-input-list-label: overflow hidden, flex, height 100%, flex 1.
    .{
        .display = .flex,
        .align_items = .center,
        .flex_grow = 1,
        .flex_shrink = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
    },
    // .quick-input-list-rows: height 100%, flex 1, overflow hidden. The
    // browser stacks two text rows here; the one-cell terminal row keeps a
    // single flex row and places detail after the description.
    .{
        .display = .flex,
        .align_items = .center,
        .flex_grow = 1,
        .flex_shrink = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
    },
    // .quick-input-list-row: flex, align-items center, flex 1.
    .{
        .display = .flex,
        .align_items = .center,
        .flex_grow = 1,
        .flex_shrink = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
    },
    // .quick-input-list-icon: fixed icon column with its gap.
    .{
        .display = .block,
        .flex_shrink = 0,
        .width = .{ .cells = 2 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
    },
    // .monaco-icon-label: flex 1 inside the quick-input row, so the
    // keybinding/actions stay at the right edge.
    .{
        .display = .flex,
        .align_items = .center,
        .flex_grow = 1,
        .flex_shrink = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
    },
    // .quick-input-list-entry-keybinding: flex 0, separated from the separator.
    .{
        .display = .flex,
        .align_items = .center,
        .flex_shrink = 0,
        .padding = .{ .left = 1 },
    },
    // .quick-input-list-label-meta: clipped detail/description text.
    .{
        .display = .block,
        .flex_shrink = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .padding = .{ .left = 1 },
    },
    // .quick-input-list-separator: margin-right 4px, description colour.
    .{
        .display = .block,
        .flex_shrink = 0,
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .padding = .{ .left = 1, .right = 1 },
    },
    // .quick-input-list-entry-action-bar: flex 0.
    .{
        .display = .flex,
        .align_items = .center,
        .flex_shrink = 0,
        .height = .{ .percent = 100 },
    },
    // One action icon in its three-cell slot, centred.
    .{
        .display = .block,
        .flex_shrink = 0,
        .width = .{ .cells = 3 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_align = .center,
    },
    // Checkbox slot: "[x] " / "[ ] ".
    .{
        .display = .block,
        .flex_shrink = 0,
        .width = .{ .cells = 4 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
    },
    // Keybinding chip: one-cell inset plus the label, background painted inline.
    .{
        .display = .flex,
        .align_items = .center,
        .flex_shrink = 0,
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    },
    // A shrinking label/description/detail run; upstream clips with
    // `text-overflow: ellipsis`, so the painter keeps the trailing marker.
    .{
        .display = .block,
        .flex_shrink = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
    },
    .{ .position = .absolute, .z_index = 2550, .overflow = .hidden },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
