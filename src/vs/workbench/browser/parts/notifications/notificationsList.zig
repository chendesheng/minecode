// Port of `src/vs/workbench/browser/parts/notifications/notificationsList.ts`.
// The row template and notification actions live in `notificationsViewer.zig`,
// mirroring upstream's split between the list wrapper and the DOM renderer.
//
// Terminal adaptation: the center and toasts share a focusable DOM overlay
// mounted under the workbench container. Message text uses the UI inline
// layout and anchors, action/toolbar/header controls are native `<button>`
// elements, and hit regions remain for the terminal keyboard focus cycle and
// tests. The notification center scrolls in a retained `ui.ScrollView`;
// browser pixel measurements, list focus tracking and ARIA announcements use
// the cell layout and accessible-label helper instead.
const std = @import("std");
const ui = @import("ui");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const notifications = @import("../../../common/notifications.zig");
const Item = notifications.NotificationViewItem;
const Model = notifications.NotificationsModel;
const ThemeColors = @import("../../themeColors.zig").ThemeColors;
const viewer = @import("notificationsViewer.zig");
const list_css = @import("media/notificationsList_css.zig");

pub const NotificationsList = struct {
    allocator: std.mem.Allocator,
    hits: std.ArrayList(Hit) = .empty,
    listener: ?ui.Listener = null,
    keyboard_hit: ?usize = null,
    focused_before_frame: ?Hit = null,
    frame_origin_x: usize = 0,
    frame_origin_y: usize = 0,
    dom_root: ?*ui.Node = null,
    links: std.ArrayList(LinkHit) = .empty,
    center_scroll: ?*ui.ScrollView = null,
    center_scroll_allocator: ?std.mem.Allocator = null,
    center_scroll_active: bool = false,
    center_scroll_offset: usize = 0,
    center_scroll_top: usize = 0,
    host: ?viewer.Host = null,
    position: notifications.NotificationsPosition = .bottom_right,
    subscriptions: std.ArrayList(SignalSubscription) = .empty,

    const LinkHit = struct {
        node: *ui.Node,
        item: *Item,
        index: usize,
        insertion_index: usize,
        clip: ui.Rect,
    };
    pub const Action = viewer.Action;
    pub const Hit = struct { rect: ui.Rect, item: ?*Item = null, action: Action };

    pub fn init(allocator: std.mem.Allocator) NotificationsList {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *NotificationsList) void {
        self.disposeSubscriptions();
        self.hits.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.subscriptions.deinit(self.allocator);
        self.unmount();
    }
    fn disposeSubscriptions(self: *NotificationsList) void {
        for (self.subscriptions.items) |subscription| subscription.dispose();
        self.subscriptions.clearRetainingCapacity();
    }
    pub fn clear(self: *NotificationsList) void {
        self.disposeSubscriptions();
        self.focused_before_frame = if (self.keyboard_hit) |index|
            if (index < self.hits.items.len) self.hits.items[index] else null
        else
            null;
        self.hits.clearRetainingCapacity();
    }
    pub fn invalidate(self: *NotificationsList) void {
        self.clear();
        self.keyboard_hit = null;
        self.focused_before_frame = null;
    }
    fn add(self: *NotificationsList, item: ?*Item, action: Action, bounds: ui.Rect) !void {
        if (bounds.floatW() > 0 and bounds.floatH() > 0) try self.hits.append(self.allocator, .{ .rect = bounds, .item = item, .action = action });
    }
    pub fn hitAt(self: *const NotificationsList, x: usize, y: usize) ?Hit {
        var i = self.hits.items.len;
        while (i != 0) {
            i -= 1;
            const hit = self.hits.items[i];
            const xx: f64 = @floatFromInt(x);
            const yy: f64 = @floatFromInt(y);
            if (xx >= hit.rect.floatX() and xx < hit.rect.floatRight() and yy >= hit.rect.floatY() and yy < hit.rect.floatBottom()) return hit;
        }
        return null;
    }
    pub fn focusAction(self: *NotificationsList, item: *Item, reverse: bool) bool {
        if (self.hits.items.len == 0) return false;
        var index = self.keyboard_hit orelse if (reverse) 0 else self.hits.items.len - 1;
        for (0..self.hits.items.len) |_| {
            index = if (reverse) (index + self.hits.items.len - 1) % self.hits.items.len else (index + 1) % self.hits.items.len;
            const hit = self.hits.items[index];
            if (hit.item == item and hit.action != .row) {
                self.keyboard_hit = index;
                return true;
            }
        }
        return false;
    }
    pub fn focusedAction(self: *NotificationsList, item: *Item) ?Hit {
        const index = self.keyboard_hit orelse return null;
        if (index >= self.hits.items.len or self.hits.items[index].item != item) return null;
        return self.hits.items[index];
    }

    fn registerHit(context: *anyopaque, item: ?*Item, action: Action, bounds: ui.Rect) anyerror!void {
        const self: *NotificationsList = @ptrCast(@alignCast(context));
        try self.add(item, action, bounds);
    }
    fn registerLink(context: *anyopaque, node: *ui.Node, item: *Item, index: usize, clip: ui.Rect) anyerror!void {
        const self: *NotificationsList = @ptrCast(@alignCast(context));
        try self.links.append(self.allocator, .{
            .node = node,
            .item = item,
            .index = index,
            .insertion_index = self.hits.items.len,
            .clip = clip,
        });
    }
    fn registerSubscription(context: *anyopaque, subscription: SignalSubscription) void {
        const self: *NotificationsList = @ptrCast(@alignCast(context));
        self.subscriptions.append(self.allocator, subscription) catch subscription.dispose();
    }
    fn sink(self: *NotificationsList) viewer.Sink {
        return .{
            .context = self,
            .add_hit = registerHit,
            .add_link = registerLink,
            .add_subscription = registerSubscription,
        };
    }

    pub fn unmount(self: *NotificationsList) void {
        self.center_scroll_active = false;
        if (self.center_scroll) |view| if (self.center_scroll_allocator) |allocator| allocator.destroy(view);
        self.center_scroll = null;
        self.center_scroll_allocator = null;
        if (self.dom_root) |root| {
            root.blur();
            if (self.listener) |listener| _ = root.removeEventListener(listener);
            root.remove();
            root.release();
            self.dom_root = null;
        }
    }

    pub fn mount(self: *NotificationsList, parent: *ui.Node) !*ui.Node {
        const root = self.dom_root orelse create: {
            const doc = parent.ownerDocument();
            try viewer.registerSheets(doc);
            const node = try doc.createElement(.div);
            try node.addClass(list_css.Class.notifications_list_container);
            try node.setAttribute("data-overlay", "notifications");
            try node.setAttribute("role", "dialog");
            try node.setAttribute("aria-label", "Notifications List");
            node.setPointerEvents(false);
            if (self.listener) |listener| {
                node.setFocusable(true);
                try node.setTabIndex(-1);
                try node.addEventListener(listener);
            }
            self.dom_root = node.retain();
            break :create node;
        };
        if (root.parent != parent) _ = try parent.appendChild(root);
        return root;
    }

    pub fn beginFrame(self: *NotificationsList, parent: *ui.Node, origin_x: usize, origin_y: usize, width: usize, height: usize) !void {
        self.frame_origin_x = origin_x;
        self.frame_origin_y = origin_y;
        self.center_scroll_active = false;
        self.links.clearRetainingCapacity();
        const root = try self.mount(parent);
        const preserved: ?*ui.Node = if (self.center_scroll) |view| view.root else null;
        var child = root.firstChild();
        while (child) |node| {
            child = node.next;
            if (node != preserved) node.remove();
        }
        if (preserved) |scroll_root| {
            var style_value = scroll_root.style();
            style_value.display = .none;
            scroll_root.setStyle(style_value) catch {};
        }
        const origin = parent.boundingRect();
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(origin_x -| origin.x.snap()) },
            .top = .{ .cells = @floatFromInt(origin_y -| origin.y.snap()) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .z_index = 2545,
        });
    }

    /// Mounts the center's persistent ScrollView below the fixed header row.
    pub fn beginCenterFrame(
        self: *NotificationsList,
        parent: *ui.Node,
        origin_x: usize,
        origin_y: usize,
        width: usize,
        height: usize,
        scroll_top: usize,
        viewport_height: usize,
        content_height: usize,
        initial_scroll: usize,
        theme: ?*const ThemeColors,
        on_scroll: ?ui.ScrollCallback,
    ) !*ui.ScrollView {
        try self.beginFrame(parent, origin_x, origin_y, width, height);
        const theme_colors = @import("../../themeColors.zig");
        const style = theme_colors.scrollbarStyle(theme);
        const background = viewer.color(theme, "notifications.background", .{ 37, 37, 38 });
        const options: ui.ScrollViewOptions = .{
            .left = 0,
            .top = @floatFromInt(scroll_top),
            .width = width,
            .height = viewport_height,
            .content_height = content_height,
            .initial_scroll = initial_scroll,
            .scrollbar = true,
            .vertical_visibility = .visible,
            .track_color = style.track,
            .thumb_color = style.thumb,
            .thumb_hover_color = style.hover,
            .thumb_active_color = style.active,
            .background = background,
            .handle_mouse_wheel = true,
            .always_consume_mouse_wheel = true,
            .wheel_scroll_scale = 1,
            .on_scroll = on_scroll,
        };
        const root = self.dom_root.?;
        if (self.center_scroll) |view| {
            if (view.doc == root.ownerDocument()) {
                if (view.root.parent != root) _ = try root.appendChild(view.root);
                view.contentNode().clearChildren();
                try view.reconfigure(options);
                self.center_scroll_active = false;
                self.center_scroll_offset = initial_scroll;
                self.center_scroll_top = scroll_top;
                return view;
            }
            if (self.center_scroll_allocator) |allocator| allocator.destroy(view);
            self.center_scroll = null;
            self.center_scroll_allocator = null;
        }
        const view = try self.allocator.create(ui.ScrollView);
        errdefer self.allocator.destroy(view);
        try view.init(root.ownerDocument(), root, options);
        self.center_scroll = view;
        self.center_scroll_allocator = self.allocator;
        self.center_scroll_active = false;
        self.center_scroll_offset = initial_scroll;
        self.center_scroll_top = scroll_top;
        return view;
    }

    fn firstTextBox(box: *const ui.LayoutBox) ?*const ui.LayoutBox {
        if (box.kind() == .text) return box;
        var child = box.firstChild();
        while (child) |value| : (child = value.next) {
            if (firstTextBox(value)) |found| return found;
        }
        return null;
    }

    pub fn endFrame(self: *NotificationsList) !void {
        const root = self.dom_root orelse return;
        const window = root.ownerDocument().defaultView().?;
        try window.ensureLayout();
        // Use the actual inline fragments, not character counts or the
        // bounding rectangle of a multiline link. Keep the original keyboard
        // hit ordering relative to the row toolbar and buttons.
        var inserted: usize = 0;
        for (self.links.items) |link| {
            const box = window.box_tree.find(link.node) orelse continue;
            const text_box = firstTextBox(box) orelse continue;
            for (text_box.asTextConst().text_fragments) |fragment| {
                const x = fragment.x.toFloat();
                const y = fragment.y.toFloat();
                const right = @min(x + fragment.width.toFloat(), link.clip.floatRight());
                if (y < link.clip.floatY() or y >= link.clip.floatBottom() or right <= x) continue;
                try self.hits.insert(self.allocator, link.insertion_index + inserted, .{
                    .rect = ui.Rect.fromFloats(x, y, right - x, 1),
                    .item = link.item,
                    .action = .{ .link = link.index },
                });
                inserted += 1;
            }
        }
        if (self.focused_before_frame) |previous| {
            // Link fragments can change when the width changes, moving the
            // indices of subsequent actions. Preserve focus on the action.
            const old_index = self.keyboard_hit;
            self.keyboard_hit = null;
            for (self.hits.items, 0..) |hit, index| {
                if (hit.item == previous.item and std.meta.eql(hit.action, previous.action)) {
                    if (self.keyboard_hit == null or old_index == index) self.keyboard_hit = index;
                }
            }
        }
    }

    fn appendBox(self: *NotificationsList, bounds: ui.Rect, background: ui.Color, foreground: ui.Color, bold: bool) !?*ui.Node {
        if (bounds.floatW() <= 0 or bounds.floatH() <= 0) return null;
        const root = self.dom_root orelse return null;
        const doc = root.ownerDocument();
        const in_scroll = self.center_scroll_active and self.center_scroll != null;
        const left = bounds.x.snap() -| self.frame_origin_x;
        var top = bounds.y.snap() -| self.frame_origin_y;
        if (in_scroll) {
            top = top +| self.center_scroll_offset -| self.center_scroll_top;
        }
        const node = try doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = @floatFromInt(top) },
            .width = .{ .cells = @floatFromInt(bounds.w.snap()) },
            .height = .{ .cells = @floatFromInt(bounds.h.snap()) },
            .background = background,
            .color = foreground,
            .bold = bold,
            .overflow = .hidden,
        });
        const parent = if (in_scroll) self.center_scroll.?.contentNode() else root;
        _ = try parent.appendChild(node);
        return node;
    }

    pub fn textRows(item: *const Item, width: usize) usize {
        return viewer.textRows(item, width);
    }
    pub fn rowHeight(item: *const Item, width: usize, base: usize) usize {
        return viewer.rowHeight(item, width, base);
    }

    /// Renders the notification-center header row. `bounds` is in frame cells;
    /// the header fills its row and records it for compositing.
    pub fn renderHeader(self: *NotificationsList, model: *const Model, bounds: ui.Rect, theme: ?*const ThemeColors) !void {
        const width = bounds.w.snap();
        if (width == 0) return;
        const fg = viewer.color(theme, "notificationCenterHeader.foreground", .{ 204, 204, 204 });
        const bg = viewer.color(theme, "notificationCenterHeader.background", .{ 48, 48, 48 });
        const row = (try self.appendBox(bounds, bg, fg, true)) orelse return;
        const doc = self.dom_root.?.ownerDocument();
        try viewer.renderHeader(doc, row, model, bounds, theme, self.host, self.sink(), self.position);
    }

    /// Renders one notification (toast or center item) into its cell bounds.
    /// The message uses normal inline layout; actions stay on the top row.
    pub fn renderItem(self: *NotificationsList, item: *Item, bounds: ui.Rect, theme: ?*const ThemeColors, focused: bool) !void {
        const width = bounds.w.snap();
        const height = bounds.h.snap();
        if (width < 6 or height == 0) return;
        const fg = viewer.color(theme, "notifications.foreground", .{ 204, 204, 204 });
        const bg = if (focused) viewer.color(theme, "list.focusBackground", .{ 41, 55, 69 }) else viewer.color(theme, "notifications.background", .{ 37, 37, 38 });
        const row = (try self.appendBox(bounds, bg, fg, false)) orelse return;
        const doc = self.dom_root.?.ownerDocument();
        try self.add(item, .row, bounds);
        try viewer.renderItem(doc, row, item, bounds, theme, focused, self.host, self.sink(), self.position);
    }
};
