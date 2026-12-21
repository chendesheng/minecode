// Port of `src/vs/workbench/browser/parts/notifications/media/notificationsList.css`.
//
// Terminal adaptation: notification rows are positioned in cells by the
// template renderer. Flex layout, pixel padding, line-height, text-overflow,
// hover/focus descendant selectors, contrast outlines and CSS variables are
// expressed with explicit node styles or resolved theme colors. The classes
// remain for the upstream row hierarchy and state hooks.
const ui = @import("ui");

pub const base: u16 = 0x02d0;
pub const Class = enum(u16) {
    notifications_list_container = base,
    notification_list_item,
    expanded,
    notification_offset_helper,
    notification_list_item_main_row,
    notification_list_item_icon,
    notification_list_item_message,
    notification_list_item_toolbar_container,
    notification_list_item_details_row,
    notification_list_item_source,
    notification_list_item_buttons_container,
    monaco_button,
    monaco_text_button,
    secondary,
    disabled,
    monaco_progress_container,
    progress_bit,
    active,
    infinite,
    discrete,
};

const styles = [_]ui.Style{
    .{ .position = .relative, .overflow = .hidden },
    .{ .position = .absolute, .overflow = .hidden },
    .{ .white_space = .normal },
    .{ .position = .absolute },
    .{ .position = .absolute, .overflow = .hidden },
    .{ .text_align = .center },
    .{ .user_select = .text },
    .{ .position = .absolute, .overflow = .hidden },
    .{ .position = .absolute, .overflow = .hidden },
    .{ .overflow = .hidden },
    .{ .position = .absolute, .overflow = .hidden },
    .{ .pointer = .pointer, .user_select = .none },
    .{ .text_align = .center, .justify_content = .center, .white_space = .pre },
    .{},
    .{ .pointer = .default, .dim = true },
    .{ .position = .absolute, .overflow = .hidden },
    .{ .position = .absolute, .height = .{ .cells = 1 } },
    .{},
    .{},
    .{},
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
