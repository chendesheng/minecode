// Port of `src/vs/workbench/browser/parts/notifications/media/notificationsActions.css`.
//
// Terminal adaptation: action spacing is assigned from cell geometry by the
// toolbar and header renderers; descendant selectors and `:first-child`
// margins have no terminal counterpart. The class records the upstream
// action-item hierarchy.
const ui = @import("ui");

pub const base: u16 = 0x0300;
pub const Class = enum(u16) {
    action_item = base,
    action_label,
};

const styles = [_]ui.Style{
    .{ .height = .{ .cells = 1 }, .flex_shrink = 0 },
    .{ .height = .{ .cells = 1 }, .white_space = .pre },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
