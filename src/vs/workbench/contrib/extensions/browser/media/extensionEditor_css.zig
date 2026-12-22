// Port of src/vs/workbench/contrib/extensions/browser/media/extensionEditor.css.
// Header and navbar only. Explicit classes replace selectors. Cell geometry
// replaces pixel metrics, font sizes, radii and line heights. The view maps
// text-transform to uppercase display labels and resolves theme colors.
const ui = @import("ui");

pub const base: u16 = 0x0320;
pub const Class = enum(u16) {
    header = base,
    icon_container,
    details,
    title,
    name,
    subtitle,
    subtitle_entry,
    actions_status_container,
    navbar,
    action_label,
    checked,
    rule,
};

const clipped: ui.Style = .{ .position = .absolute, .overflow = .hidden };
const bottom: ui.Style = .{ .border = .{ .bottom = 1 }, .border_style = .single };
pub const styles = [_]ui.Style{
    clipped, // header
    clipped, // icon-container
    .{ .position = .absolute, .overflow = .hidden, .user_select = .text },
    .{ .display = .flex, .height = .{ .cells = 1 }, .gap = .{ .column = 2 }, .overflow = .hidden },
    .{ .bold = true, .white_space = .pre },
    clipped, // subtitle
    .{ .position = .absolute, .white_space = .pre, .height = .{ .cells = 1 }, .overflow = .hidden, .text_overflow = .ellipsis },
    clipped, // actions-status-container
    .{ .position = .absolute, .height = .{ .cells = 2 }, .overflow = .hidden, .pointer_events = .auto },
    .{
        .position = .absolute,
        .top = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
        .user_select = .none,
        .pointer = .pointer,
        .padding = .{ .left = 1, .right = 1 },
        .margin = .all(0),
        .bold = false,
    },
    bottom, // checked
    .{ .position = .absolute, .width = .{ .percent = 100 }, .height = .{ .cells = 1 }, .border = bottom.border, .border_style = .single, .pointer_events = .none },
};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
