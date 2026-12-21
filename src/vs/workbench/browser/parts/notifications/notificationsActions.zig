// Port of `src/vs/workbench/browser/parts/notifications/notificationsActions.ts`.
//
// Terminal adaptation: action subclasses execute through the notification
// controller callbacks in `notificationsCommands.zig` / `notificationsViewer.zig`.
// The command IDs, labels and codicon/fallback glyphs mirror the upstream
// actions so toolbars in the center, toasts and notification rows share one
// source of truth.
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const Icon = icon_presentation.Icon;
const Codicon = codicons.Codicon;

pub const clear_notification = "notification.clear";
pub const expand_notification = "notification.expand";
pub const collapse_notification = "notification.collapse";
pub const clear_all_notifications = "notifications.clearAll";
pub const hide_notifications_center = "notifications.hideList";
pub const toggle_do_not_disturb_mode = "notifications.toggleDoNotDisturbMode";
pub const toggle_do_not_disturb_mode_by_source = "notifications.toggleDoNotDisturbModeBySource";
pub const configure_do_not_disturb_mode = "workbench.action.configureDoNotDisturbMode";
pub const configure_notifications_position = "workbench.action.configureNotificationsPosition";
pub const configure_notification = "workbench.action.configureNotification";
pub const copy_notification_message = "workbench.action.copyNotificationMessage";

pub const clearIcon = icon_presentation.codicon(Codicon.close, "x");
pub const clearAllIcon = icon_presentation.codicon(Codicon.clearAll, "C");
pub const hideIcon = icon_presentation.codicon(Codicon.chevronDown, "▾");
pub const hideUpIcon = icon_presentation.codicon(Codicon.chevronUp, "▴");
pub const expandIcon = icon_presentation.codicon(Codicon.chevronUp, "▴");
pub const expandDownIcon = icon_presentation.codicon(Codicon.chevronDown, "▾");
pub const collapseIcon = icon_presentation.codicon(Codicon.chevronDown, "▾");
pub const collapseUpIcon = icon_presentation.codicon(Codicon.chevronUp, "▴");
pub const configureIcon = icon_presentation.codicon(Codicon.gear, "⚙");
pub const doNotDisturbIcon = icon_presentation.codicon(Codicon.bellSlash, "D");
pub const positionIcon = icon_presentation.codicon(Codicon.arrowSwap, "⇅");

pub const clearLabel = "Clear Notification";
pub const clearAllLabel = "Clear All Notifications";
pub const toggleDoNotDisturbLabel = "Toggle Do Not Disturb Mode";
pub const configureDoNotDisturbLabel = "Configure Do Not Disturb...";
pub const configurePositionLabel = "Configure Notifications Position...";
pub const hideLabel = "Hide Notifications";
pub const expandLabel = "Expand Notification";
pub const collapseLabel = "Collapse Notification";
pub const configureLabel = "More Actions...";
pub const copyLabel = "Copy Text";

pub fn getNotificationExpandIcon(position: @import("../../../common/notifications.zig").NotificationsPosition) Icon {
    return if (position == .top_right) expandDownIcon else expandIcon;
}

pub fn getNotificationCollapseIcon(position: @import("../../../common/notifications.zig").NotificationsPosition) Icon {
    return if (position == .top_right) collapseUpIcon else collapseIcon;
}
