// Port of the notification list/viewer in
// `src/vs/workbench/browser/parts/notifications/notificationsList.ts` and
// `notificationsViewer.ts`.
//
// Terminal adaptation: rows occupy cells and actions/explicit links have hit
// regions rather than browser DOM targets. The rows themselves are retained
// DOM nodes: the list owns a one-shot "widget document" per render pass
// (`beginFrame`/`endFrame`), builds absolutely positioned row/text boxes in it,
// and composites only the rectangles it painted into the frame grid. Wrapped
// message text is laid out by the same cell measurement the former
// `ui.paint.drawText` calls used, so the wrapping and link hit boxes are
// unchanged. ARIA labels and browser pixel measurements are not used by the
// terminal.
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
    /// Widget document for the current render pass. It is sized to the
    /// notification column and the frame height, so rows can be built at their
    /// absolute frame coordinates minus the column origin.
    surface: ?ui.Surface = null,
    frame_origin_x: usize = 0,
    frame_origin_y: usize = 0,
    frame_rects: std.ArrayList(ui.Rect) = .empty,
    dom_root: ?*ui.Node = null,

    pub const Action = union(enum) { row, close, toggle, primary: usize, secondary: usize, link: usize, clear_all, hide, filter };
    pub const Hit = struct { rect: ui.Rect, item: ?*Item = null, action: Action };

    pub fn init(allocator: std.mem.Allocator) NotificationsList {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *NotificationsList) void {
        self.hits.deinit(self.allocator);
        self.frame_rects.deinit(self.allocator);
        if (self.surface) |*surface| surface.deinit();
        self.surface = null;
        self.dom_root = null;
    }
    pub fn clear(self: *NotificationsList) void {
        self.hits.clearRetainingCapacity();
    }
    pub fn invalidate(self: *NotificationsList) void {
        self.clear();
        self.keyboard_hit = null;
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

    pub fn textRows(item: *const Item, width: usize) usize {
        if (!item.expanded) return 1;
        var chars: usize = 0;
        for (item.message.linked_text.nodes) |node| {
            const text = if (node == .text) node.text else node.link.label;
            chars += std.unicode.utf8CountCodepoints(text) catch text.len;
        }
        const available = @max(width -| 6, 1);
        return @max(1, (chars + available - 1) / available);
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
        _ = try domText.append(doc, row, 1, 0, width -| 1, if (model.notifications.items.len == 0) "No new notifications" else "Notifications", .{ .color = fg, .bold = true });
        if (width < 12) return;
        const clear_icon = iconText(theme, icon_presentation.codicon(codicons.Codicon.clearAll, "[Clear]"));
        const filter_icon = iconText(theme, icon_presentation.codicon(codicons.Codicon.bellSlash, "[D]"));
        const hide_icon = iconText(theme, icon_presentation.codicon(codicons.Codicon.chevronDown, "[v]"));
        var header_buf: [160]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "{s} {s} {s}", .{ clear_icon, filter_icon, hide_icon }) catch "[Clear] [D] [v]";
        _ = try domText.append(doc, row, width -| 15, 0, 15, header, .{ .color = fg, .bold = true });
        const x = ui.cell.snap(bounds.x);
        const y = ui.cell.snap(bounds.y);
        try self.add(null, .clear_all, rect(x + width -| 15, y, 7, 1));
        try self.add(null, .filter, rect(x + width -| 7, y, 3, 1));
        try self.add(null, .hide, rect(x + width -| 3, y, 3, 1));
    }

    /// Renders one notification (toast or center item) into its cell bounds.
    /// The wrapping loop and the hit-box order are the same as the former cell
    /// painter; only the drawing became DOM spans.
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

        const message_x: usize = 3;
        const available = width - 6;
        const message_rows = @min(textRows(item, width), height);
        var text_row: usize = 0;
        var col: usize = 0;
        for (item.message.linked_text.nodes, 0..) |node, node_index| {
            const text = if (node == .text) node.text else node.link.label;
            var start: usize = 0;
            while (start < text.len and text_row < message_rows) {
                var end = start;
                var cells: usize = 0;
                while (end < text.len) {
                    const bytes = @min(std.unicode.utf8ByteSequenceLength(text[end]) catch 1, text.len - end);
                    const count = doc.measureText(text[end .. end + bytes]);
                    if (col + cells + count > available) break;
                    cells += count;
                    end += bytes;
                }
                if (end == start) {
                    text_row += 1;
                    col = 0;
                    if (text_row < message_rows and available == 1) start += @min(std.unicode.utf8ByteSequenceLength(text[start]) catch 1, text.len - start);
                    continue;
                }
                const is_link = node == .link;
                const paint: domText.Paint = if (is_link)
                    .{ .color = color(theme, "notificationLink.foreground", .{ 55, 148, 223 }), .underline = true, .pointer = .pointer }
                else
                    .{ .color = fg };
                _ = try domText.append(doc, row, message_x + col, text_row, cells, text[start..end], paint);
                if (is_link) try self.add(item, .{ .link = node_index }, rect(x + message_x + col, y + text_row, cells, 1));
                start = end;
                col += cells;
                if (start < text.len) {
                    text_row += 1;
                    col = 0;
                }
            }
            if (text_row >= message_rows) break;
        }

        if (item.canCollapse()) {
            const toggle = if (item.expanded)
                iconText(theme, icon_presentation.codicon(codicons.Codicon.chevronDown, "v"))
            else
                iconText(theme, icon_presentation.codicon(codicons.Codicon.chevronUp, "^"));
            _ = try domText.append(doc, row, width - 3, 0, 1, toggle, .{ .color = fg });
            try self.add(item, .toggle, rect(x + width - 3, y, 1, 1));
        }
        if (!item.hasActiveProgress()) {
            _ = try domText.append(doc, row, width - 1, 0, 1, iconText(theme, icon_presentation.codicon(codicons.Codicon.close, "x")), .{ .color = fg });
            try self.add(item, .close, rect(x + width - 1, y, 1, 1));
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
                    const selected = self.keyboard_hit == self.hits.items.len;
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
                    if (action.enabled()) try self.add(item, if (group == 0) .{ .primary = index } else .{ .secondary = index }, rect(x + action_x, y + next_row, cells, 1));
                    action_x += cells + 1;
                }
            }
        }
    }
};
