// Port of `src/vs/editor/contrib/gotoSymbol/browser/peek/referencesWidget.css`.
//
// Browser-only rules are omitted: descendant selectors, CSS variable
// references (resolved to inline `Style` values at the widget boundary),
// `box-sizing`, pixel line-height, `padding: 3em 0`, `border-width` and the
// high-contrast selector variants. The terminal layout classes keep the same
// regions (messages, split preview, reference tree, file row, count badge and
// match highlight) in whole cells.
const ui = @import("ui");

pub const base: u16 = 0x02c0;

pub const Class = enum(u16) {
    /// `.reference-zone-widget`
    reference_zone_widget = base,
    /// `.inline`
    inline_,
    /// `.messages`
    messages,
    /// `.ref-tree`
    ref_tree,
    /// `.reference`
    reference,
    /// `.reference-file`
    reference_file,
    /// `.count`
    count,
    /// `.referenceMatch`
    reference_match,
    /// `.highlight`
    highlight,
    /// `.preview`
    preview,
    /// `.reference-zone-widget .body` split cover
    body,
    /// One-cell vertical split sash
    sash,
};

const styles = [_]ui.Style{
    .{ .position = .relative, .overflow = .hidden },
    .{ .position = .absolute, .overflow = .hidden },
    .{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .text_align = .center, .padding = .{ .top = 1 }, .overflow = .hidden },
    .{ .position = .relative, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .overflow = .hidden },
    .{ .position = .relative, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .white_space = .nowrap, .overflow = .hidden },
    .{ .display = .flex, .flex_direction = .row, .align_items = .center, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .white_space = .nowrap, .overflow = .hidden },
    .{ .margin = .{ .left = .auto }, .flex_shrink = 0, .padding = .{ .left = 1, .right = 1 }, .white_space = .nowrap },
    .{ .position = .relative, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .white_space = .nowrap, .overflow = .hidden },
    .{ .white_space = .nowrap, .overflow = .hidden },
    .{ .position = .relative, .overflow = .hidden },
    .{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .overflow = .hidden },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .width = .{ .cells = 1 }, .height = .{ .percent = 100 }, .background = .{ .r = 60, .g = 60, .b = 60 } },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
