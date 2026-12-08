// Port of the notification list/viewer in
// `src/vs/workbench/browser/parts/notifications/notificationsList.ts` and
// `notificationsViewer.ts`.
//
// Terminal adaptation: rows occupy cells and actions/explicit links have hit
// regions rather than browser DOM targets. The rows themselves are retained
// DOM nodes: the list owns a one-shot "widget document" per render pass
// (`beginFrame`/`endFrame`), builds absolutely positioned row/text boxes in it,
// and composites only the rectangles it painted into the frame grid. Message
// text uses the UI library inline layout, matching the upstream notification
// offset helper and message renderer; link hit regions come from the resulting
// text fragments. ARIA labels and browser pixel measurements are not used.
const std = @import("std");
const ui = @import("ui");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const domText = @import("../../../../base/browser/ui/domText.zig");
const Item = @import("../../../common/notifications.zig").NotificationViewItem;
const Model = @import("../../../common/notifications.zig").NotificationsModel;
const ThemeColors = @import("../../themeColors.zig").ThemeColors;

pub const NotificationsList = struct {
    allocator: std.mem.Allocator,
    hits: std.ArrayList(Hit) = .empty,
    keyboard_hit: ?usize = null,
    focused_before_frame: ?Hit = null,
    /// Widget document for the current render pass. It is sized to the
    /// notification column and the frame height, so rows can be built at their
    /// absolute frame coordinates minus the column origin.
    surface: ?ui.Surface = null,
    frame_origin_x: usize = 0,
    frame_origin_y: usize = 0,
    frame_rects: std.ArrayList(ui.Rect) = .empty,
    dom_root: ?*ui.Node = null,
    links: std.ArrayList(LinkHit) = .empty,

    const LinkHit = struct {
        node: *ui.Node,
        item: *Item,
        index: usize,
        insertion_index: usize,
        clip: ui.Rect,
    };
    const message_x = 4;
    const right_padding = 1;
    const toolbar_gap = 1;

    pub const Action = union(enum) { row, close, toggle, primary: usize, secondary: usize, link: usize, clear_all, hide, filter };
    pub const Hit = struct { rect: ui.Rect, item: ?*Item = null, action: Action };

    pub fn init(allocator: std.mem.Allocator) NotificationsList {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *NotificationsList) void {
        self.hits.deinit(self.allocator);
        self.frame_rects.deinit(self.allocator);
        self.links.deinit(self.allocator);
        if (self.surface) |*surface| surface.deinit();
        self.surface = null;
        self.dom_root = null;
    }
    pub fn clear(self: *NotificationsList) void {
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
        if (bounds.w > 0 and bounds.h > 0) try self.hits.append(self.allocator, .{ .rect = bounds, .item = item, .action = action });
    }
    pub fn hitAt(self: *const NotificationsList, x: usize, y: usize) ?Hit {
        var i = self.hits.items.len;
        while (i != 0) {
            i -= 1;
            const hit = self.hits.items[i];
            const xx: f64 = @floatFromInt(x);
            const yy: f64 = @floatFromInt(y);
            if (xx >= hit.rect.x and xx < hit.rect.right() and yy >= hit.rect.y and yy < hit.rect.bottom()) return hit;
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
    fn iconText(theme: ?*const ThemeColors, value: icon_presentation.Icon) []const u8 {
        return if (theme) |colors| colors.icon(value) else value.fallback;
    }

    fn color(theme: ?*const ThemeColors, id: []const u8, fallback: [3]u8) ui.Color {
        return if (theme) |palette| palette.color(id, fallback) else .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
    }
    fn rect(x: usize, y: usize, width: usize, height: usize) ui.Rect {
        return .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .w = @floatFromInt(width), .h = @floatFromInt(height) };
    }

    /// Opens a render pass: clears the widget document, installs the frame
    /// root and starts recording the rectangles that end up painted.
    pub fn beginFrame(self: *NotificationsList, origin_x: usize, origin_y: usize, width: usize, height: usize) !void {
        if (width == 0 or height == 0) return;
        if (self.surface) |*surface| {
            try surface.resize(width, height);
        } else {
            self.surface = try ui.Surface.init(self.allocator, .{ .cols = width, .rows = height });
        }
        self.frame_origin_x = origin_x;
        self.frame_origin_y = origin_y;
        self.frame_rects.clearRetainingCapacity();
        self.links.clearRetainingCapacity();
        const doc = self.surface.?.document();
        doc.clear();
        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
        });
        doc.setRoot(root);
        self.dom_root = root;
    }

    /// Paints the widget document and composites only the painted rectangles,
    /// so the notification list never clears the editor cells below it.
    pub fn endFrame(self: *NotificationsList, grid: *ui.CellGrid) !void {
        const surface = if (self.surface) |*value| value else return;
        try surface.paintFrame();
        // Use the actual inline fragments, not character counts or the
        // bounding rectangle of a multiline link. Keep the original keyboard
        // hit ordering relative to the row toolbar and buttons.
        var inserted: usize = 0;
        for (self.links.items) |link| {
            const text_box = surface.box_tree.find(link.node) orelse continue;
            for (text_box.text_fragments) |fragment| {
                const x = fragment.x + @as(f64, @floatFromInt(self.frame_origin_x));
                const y = fragment.y + @as(f64, @floatFromInt(self.frame_origin_y));
                const right = @min(x + fragment.width, link.clip.right());
                if (y < link.clip.y or y >= link.clip.bottom() or right <= x) continue;
                try self.hits.insert(self.allocator, link.insertion_index + inserted, .{
                    .rect = .{ .x = x, .y = y, .w = right - x, .h = 1 },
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
        for (self.frame_rects.items) |painted| {
            // The widget surface is column-sized, so a painted rect uses its
            // own source offsets instead of `blit`'s top-left origin.
            try grid.blitSub(
                surface.grid(),
                ui.cell.snap(painted.x),
                ui.cell.snap(painted.y),
                ui.cell.snap(painted.x) -| self.frame_origin_x,
                ui.cell.snap(painted.y) -| self.frame_origin_y,
                ui.cell.snap(painted.w),
                ui.cell.snap(painted.h),
            );
        }
    }

    fn record(self: *NotificationsList, bounds: ui.Rect) !void {
        try self.frame_rects.append(self.allocator, bounds);
    }

    /// Appends a filled box at `bounds` (absolute frame cells) and records it
    /// for compositing. Returns the box node in frame-local coordinates.
    fn appendBox(self: *NotificationsList, bounds: ui.Rect, background: ui.Color, foreground: ui.Color, bold: bool) !?*ui.Node {
        if (bounds.w <= 0 or bounds.h <= 0) return null;
        const surface = if (self.surface) |*value| value else return null;
        const doc = surface.document();
        const left = ui.cell.snap(bounds.x) -| self.frame_origin_x;
        const top = ui.cell.snap(bounds.y) -| self.frame_origin_y;
        const node = try doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = @floatFromInt(top) },
            .width = .{ .cells = @floatFromInt(ui.cell.snap(bounds.w)) },
            .height = .{ .cells = @floatFromInt(ui.cell.snap(bounds.h)) },
            .background = background,
            .color = foreground,
            .bold = bold,
            .overflow = .hidden,
        });
        if (self.dom_root) |root| _ = try root.appendChild(node);
        try self.record(bounds);
        return node;
    }

    /// Reserve the same message width for the offset helper and renderer.
    /// The severity icon has a space on either side, plus terminal glyph
    /// clearance; toolbar actions have a gap and a right inset.
    fn messageWidth(item: *const Item, width: usize) usize {
        const actions: usize = @as(usize, @intFromBool(item.canCollapse())) + @intFromBool(!item.hasActiveProgress());
        return width -| (message_x + right_padding + actions * (1 + toolbar_gap));
    }

    fn createMessage(doc: *ui.Document, item: *const Item, width: usize, theme: ?*const ThemeColors) !*ui.Node {
        const message = try doc.createElement(.div);
        try message.setStyle(.{
            .width = .{ .cells = @floatFromInt(width) },
            .white_space = if (item.expanded) .normal else .nowrap,
            .overflow_wrap = .break_word,
            .overflow = .hidden,
            .text_overflow = .ellipsis,
        });
        for (item.message.linked_text.nodes) |node| {
            const text = try doc.createText(if (node == .text) node.text else node.link.label);
            if (node == .link) try text.setStyle(.{
                .color = color(theme, "notificationLink.foreground", .{ 55, 148, 223 }),
                .underline = true,
                .pointer = .pointer,
            });
            _ = try message.appendChild(text);
        }
        return message;
    }

    // Upstream NotificationsListDelegate measures the same rendered message
    // in an offset helper before assigning the list row height.
    fn computePreferredHeight(item: *const Item, width: usize) !usize {
        const available = messageWidth(item, width);
        if (!item.expanded or available == 0) return 1;
        var doc = try ui.Document.init(item.allocator, .{ .cols = available, .rows = 1 });
        defer doc.deinit();
        const message = try createMessage(&doc, item, available, null);
        doc.setRoot(message);
        try ui.layout.layoutDocument(&doc);
        return @max(1, ui.cell.snap(message.asElement().rect.h));
    }

    pub fn textRows(item: *const Item, width: usize) usize {
        return computePreferredHeight(item, width) catch 1;
    }
    pub fn rowHeight(item: *const Item, width: usize, base: usize) usize {
        return base + textRows(item, width) - 1 + @intFromBool(item.expanded and item.source != null) + @intFromBool(item.actions.primary.len != 0 or item.actions.secondary.len != 0) + @intFromBool(item.hasActiveProgress());
    }

    /// Renders the notification-center header row. `bounds` is in frame cells;
    /// the header fills its row and records it for compositing.
    pub fn renderHeader(self: *NotificationsList, model: *const Model, bounds: ui.Rect, theme: ?*const ThemeColors) !void {
        const width = ui.cell.snap(bounds.w);
        if (width == 0) return;
        const fg = color(theme, "notificationCenterHeader.foreground", .{ 204, 204, 204 });
        const bg = color(theme, "notificationCenterHeader.background", .{ 48, 48, 48 });
        const row = (try self.appendBox(bounds, bg, fg, true)) orelse return;
        const doc = self.surface.?.document();
        const x = ui.cell.snap(bounds.x);
        const y = ui.cell.snap(bounds.y);
        const icons = [_]struct { icon: []const u8, action: Action }{
            .{ .icon = iconText(theme, icon_presentation.codicon(codicons.Codicon.clearAll, "[Clear]")), .action = .clear_all },
            .{ .icon = iconText(theme, icon_presentation.codicon(codicons.Codicon.bellSlash, "[D]")), .action = .filter },
            .{ .icon = iconText(theme, icon_presentation.codicon(codicons.Codicon.chevronDown, "[v]")), .action = .hide },
        };
        // Size each action independently so both plain and codicon
        // presentation align with the right edge and their hit boxes.
        var right = width -| right_padding;
        var positions: [icons.len]?usize = @splat(null);
        var i = icons.len;
        while (i > 0) {
            i -= 1;
            const cells = doc.measureText(icons[i].icon);
            if (right < cells + 1) break;
            right -= cells;
            positions[i] = right;
            if (i > 0) right -|= toolbar_gap;
        }
        _ = try domText.append(doc, row, 1, 0, right -| 1, if (model.notifications.items.len == 0) "No new notifications" else "Notifications", .{ .color = fg, .bold = true });
        for (icons, positions) |entry, position| {
            const left = position orelse continue;
            const cells = try domText.append(doc, row, left, 0, doc.measureText(entry.icon), entry.icon, .{ .color = fg, .bold = true });
            try self.add(null, entry.action, rect(x + left, y, cells, 1));
        }
    }

    /// Renders one notification (toast or center item) into its cell bounds.
    /// The message uses normal inline layout; actions stay on the top row.
    pub fn renderItem(self: *NotificationsList, item: *Item, bounds: ui.Rect, theme: ?*const ThemeColors, focused: bool) !void {
        const x = ui.cell.snap(bounds.x);
        const y = ui.cell.snap(bounds.y);
        const width = ui.cell.snap(bounds.w);
        const height = ui.cell.snap(bounds.h);
        if (width < 6 or height == 0) return;
        const fg = color(theme, "notifications.foreground", .{ 204, 204, 204 });
        const bg = if (focused) color(theme, "list.focusBackground", .{ 41, 55, 69 }) else color(theme, "notifications.background", .{ 37, 37, 38 });
        const row = (try self.appendBox(bounds, bg, fg, false)) orelse return;
        const doc = self.surface.?.document();
        try self.add(item, .row, bounds);

        const severity_color = switch (item.severity) {
            .Error => color(theme, "notificationsErrorIcon.foreground", .{ 244, 88, 88 }),
            .Warning => color(theme, "notificationsWarningIcon.foreground", .{ 204, 167, 0 }),
            else => color(theme, "notificationsInfoIcon.foreground", .{ 55, 148, 223 }),
        };
        const severity_icon = switch (item.severity) {
            .Error => iconText(theme, icon_presentation.codicon(codicons.Codicon.@"error", "!")),
            .Warning => iconText(theme, icon_presentation.codicon(codicons.Codicon.warning, "!")),
            else => iconText(theme, icon_presentation.codicon(codicons.Codicon.info, "i")),
        };
        _ = try domText.append(doc, row, 1, 0, 1, severity_icon, .{ .color = severity_color, .bold = true });

        const available = messageWidth(item, width);
        const message_rows = @min(try computePreferredHeight(item, width), height);
        if (available > 0) {
            const message = try createMessage(doc, item, available, theme);
            try message.setStyleField(.position, .absolute);
            try message.setStyleField(.left, .{ .cells = message_x });
            try message.setStyleField(.top, .{ .cells = 0 });
            try message.setStyleField(.height, .{ .cells = @floatFromInt(message_rows) });
            _ = try row.appendChild(message);
            var child = message.first_child;
            for (item.message.linked_text.nodes, 0..) |node, node_index| {
                const text = child orelse break;
                child = text.next;
                if (node == .link) try self.links.append(self.allocator, .{
                    .node = text,
                    .item = item,
                    .index = node_index,
                    .insertion_index = self.hits.items.len,
                    .clip = rect(x + message_x, y, available, message_rows),
                });
            }
        }

        var right = width -| right_padding;
        const close = !item.hasActiveProgress();
        if (close) right -|= 1 + toolbar_gap;
        if (item.canCollapse() and right > 0) {
            const toggle = if (item.expanded)
                iconText(theme, icon_presentation.codicon(codicons.Codicon.chevronDown, "v"))
            else
                iconText(theme, icon_presentation.codicon(codicons.Codicon.chevronUp, "^"));
            _ = try domText.append(doc, row, right - 1, 0, 1, toggle, .{ .color = fg });
            try self.add(item, .toggle, rect(x + right - 1, y, 1, 1));
        }
        if (close) {
            const left = width - right_padding - 1;
            _ = try domText.append(doc, row, left, 0, 1, iconText(theme, icon_presentation.codicon(codicons.Codicon.close, "x")), .{ .color = fg });
            try self.add(item, .close, rect(x + left, y, 1, 1));
        }

        var next_row = message_rows;
        if (item.expanded) if (item.source) |source| {
            if (next_row < height) {
                _ = try domText.append(doc, row, message_x, next_row, width -| message_x, "Source: ", .{ .color = fg });
                _ = try domText.append(doc, row, message_x + 8, next_row, width -| (message_x + 8), source, .{ .color = fg });
                next_row += 1;
            }
        };
        if (item.hasActiveProgress() and next_row < height) {
            const state = item.progress_value.?.state;
            var buffer: [48]u8 = undefined;
            const text = if (state.total) |total| std.fmt.bufPrint(&buffer, "{d}/{d}", .{ state.worked orelse 0, total }) catch "Working..." else "Working...";
            _ = try domText.append(doc, row, message_x, next_row, width -| message_x, text, .{ .color = fg });
            next_row += 1;
        }
        if (next_row < height) {
            var action_x: usize = message_x;
            for ([_][]const @import("../../../../base/common/actions.zig").IAction{ item.actions.primary, item.actions.secondary }, 0..) |actions, group| {
                for (actions, 0..) |action, index| {
                    const label = action.label();
                    const cells = doc.measureText(label) + 2;
                    if (action_x + cells > width) break;
                    const hit_action: Action = if (group == 0) .{ .primary = index } else .{ .secondary = index };
                    const selected = if (self.focused_before_frame) |previous|
                        previous.item == item and std.meta.eql(previous.action, hit_action)
                    else
                        false;
                    const button_fg = color(theme, if (group == 0) "button.foreground" else "button.secondaryForeground", .{ 255, 255, 255 });
                    const button_bg = color(theme, if (group == 0) "button.background" else "button.secondaryBackground", .{ 14, 99, 156 });
                    const button = try doc.createElement(.div);
                    try button.setStyle(.{
                        .position = .absolute,
                        .left = .{ .cells = @floatFromInt(action_x) },
                        .top = .{ .cells = @floatFromInt(next_row) },
                        .width = .{ .cells = @floatFromInt(cells) },
                        .height = .{ .cells = 1 },
                        .background = button_bg,
                        .color = button_fg,
                        .overflow = .hidden,
                    });
                    _ = try row.appendChild(button);
                    _ = try domText.append(doc, button, 1, 0, cells -| 2, label, .{
                        .color = button_fg,
                        .dim = !action.enabled(),
                        .underline = action.enabled() and selected,
                    });
                    if (action.enabled()) try self.add(item, hit_action, rect(x + action_x, y + next_row, cells, 1));
                    action_x += cells + 1;
                }
            }
        }
    }
};
