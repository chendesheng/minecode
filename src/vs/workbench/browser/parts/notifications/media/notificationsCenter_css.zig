// Port of `src/vs/workbench/browser/parts/notifications/media/notificationsCenter.css`.
//
// Terminal adaptation: the center container is placed by the workbench
// overlay, and the header is a positioned cell row with a title and a toolbar
// of native buttons. Flex layout, pixel padding, text-transform, borders,
// radii, shadows, overflow and descendant selectors are replaced by explicit
// cell geometry and screen-reader text.
const ui = @import("ui");

pub const base: u16 = 0x0310;
pub const Class = enum(u16) {
    notifications_center_header = base,
    notifications_center_header_title,
    notifications_center_header_toolbar,
    position_bottom_right,
    position_bottom_left,
    position_top_right,
};

const styles = [_]ui.Style{
    .{ .position = .absolute, .width = .{ .percent = 100 } },
    .{ .bold = true, .user_select = .none },
    .{ .position = .absolute, .overflow = .hidden },
    .{},
    .{},
    .{},
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
