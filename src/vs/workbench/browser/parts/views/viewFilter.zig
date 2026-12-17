// Port of src/vs/workbench/browser/parts/views/viewFilter.ts.
// The terminal reveals a one-row control on demand. InputBox owns editing,
// selection and the native caret. The panel supplies layout and colors.
const std = @import("std");
const ui = @import("ui");
const css = @import("media/views_css.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");

const actions = @import("../../../../platform/actions/common/actions.zig");
const view_filter_menu = actions.MenuId{ .id = "menu.view.filter" };
pub const view_filter_submenu = actions.MenuId{ .id = "submenu.view.filter" };

pub fn registerFilterMenu(registry: *actions.MenuRegistry) !void {
    try registry.appendSubmenuItem(view_filter_menu, .{
        .submenu = view_filter_submenu,
        .title = "More Filters...",
        .group = "navigation",
        .icon = @import("../../../../base/common/codicons.zig").Codicon.filter.id,
    });
}

pub const FilterWidget = struct {
    pub const delay_ms = 300;
    const Placement = struct { parent: *ui.Node, bounds: ui.Rect, content: ui.Rect };
    allocator: std.mem.Allocator,
    input: ui.InputBox,
    history: std.array_list.Managed([]u8),
    history_index: ?usize = null,
    focus_key: contextkey.IContextKey,
    on_did_change_filter_text: Emitter([]const u8),
    delayed_filter_update: dispatch.Task,

    on_did_accept_filter_text: Emitter(void),
    placement: ?Placement = null,
    element: ?*ui.Node = null,
    holder: *ui.Node = undefined,
    controls: *ui.Node = undefined,
    badge: *ui.Node = undefined,
    more_filters_checked: bool = false,
    badge_text: std.ArrayList(u8) = .empty,
    badge_foreground: ui.Color = undefined,
    badge_background: ui.Color = undefined,
    pending_focus: bool = false,

    pub fn init(allocator: std.mem.Allocator, key: contextkey.IContextKey, window: *dispatch.Queue) FilterWidget {
        return .{
            .allocator = allocator,
            .input = .init(allocator),
            .focus_key = key,
            .delayed_filter_update = .{ .queue = window, .run = onDidInputChange },
            .history = .init(allocator),
            .on_did_change_filter_text = .init(allocator),
            .on_did_accept_filter_text = .init(allocator),
        };
    }

    pub fn deinit(self: *FilterWidget) void {
        self.delayed_filter_update.schedule(null);
        self.blur();
        if (self.element) |element| {
            element.remove();
            element.release();
        }
        self.input.deinit();
        self.badge_text.deinit(self.allocator);
        self.focus_key.dispose();
        for (self.history.items) |entry| self.allocator.free(entry);
        self.history.deinit();
        self.on_did_change_filter_text.deinit();
        self.on_did_accept_filter_text.deinit();
    }

    pub fn hasFocus(self: *const FilterWidget) bool {
        return self.input.focused;
    }

    pub fn getFilterText(self: *const FilterWidget) []const u8 {
        return self.input.getValue();
    }

    // FilterWidget.createInput initializes the value before subscribing.
    pub fn restoreText(self: *FilterWidget, value: []const u8) !void {
        self.delayed_filter_update.schedule(null);
        const listener = self.input.on_change;
        self.input.on_change = null;
        defer self.input.on_change = listener;
        try self.input.setValue(value);
    }

    pub fn setFilterText(self: *FilterWidget, value: []const u8) !void {
        self.input.callback_context = self;
        self.input.on_change = onChange;
        const index = self.history_index;
        defer self.history_index = index;
        try self.input.setValue(value);
    }

    pub fn clearFilterText(self: *FilterWidget) !void {
        self.history_index = null;
        try self.setFilterText("");
    }

    pub fn focus(self: *FilterWidget) void {
        self.history_index = null;
        self.pending_focus = true;
        self.update() catch self.blur();
    }

    pub fn blur(self: *FilterWidget) void {
        self.pending_focus = false;
        if (self.input.currentNode()) |node| node.blur();
    }

    pub fn checkMoreFilters(self: *FilterWidget, checked: bool) void {
        if (self.more_filters_checked == checked) return;
        self.more_filters_checked = checked;
        self.update() catch {};
    }

    pub fn updateBadge(self: *FilterWidget, message: ?[]const u8) void {
        const label = message orelse "";
        self.badge_text.ensureTotalCapacity(self.allocator, label.len) catch return;
        self.badge_text.clearRetainingCapacity();
        self.badge_text.appendSliceAssumeCapacity(label);
        self.update() catch {};
    }

    pub fn layout(self: *FilterWidget, parent: *ui.Node, bounds: ui.Rect, content: ui.Rect, foreground: ui.Color, background: ui.Color, badge_foreground: ui.Color, badge_background: ui.Color) void {
        self.badge_foreground = badge_foreground;
        self.badge_background = badge_background;
        self.placement = .{ .parent = parent, .bounds = bounds, .content = content };
        self.input.color = foreground;
        self.input.background = background;
        self.update() catch {};
    }

    fn create(self: *FilterWidget, parent: *ui.Node, width: usize) !void {
        const doc = parent.ownerDocument();
        const root = try doc.createElement(.div);
        errdefer root.remove();
        try root.addClass(css.Class.viewpane_filter);
        const label = try doc.createElement(.div);
        _ = try root.appendChild(label);
        try label.addClass(css.Class.label);
        _ = try label.appendChild(try doc.createText("Filter: "));
        self.holder = try doc.createElement(.div);
        _ = try root.appendChild(self.holder);
        try self.holder.addClass(css.Class.input);
        self.badge = try doc.createElement(.div);
        _ = try root.appendChild(self.badge);
        try self.badge.addClass(css.Class.badge);
        self.controls = try doc.createElement(.div);
        _ = try root.appendChild(self.controls);
        try self.controls.addClass(css.Class.controls);
        _ = try self.controls.appendChild(try doc.createText("Esc clears"));
        self.input.callback_context = self;
        self.input.on_change = onChange;
        self.input.on_enter = onAccept;
        self.input.on_escape = onEscape;
        errdefer self.input.releaseNode();
        const node = try self.input.build(doc, width);
        _ = try self.holder.appendChild(node);
        try node.addEventListener(.{
            .context = self,
            .key_down = onKeyDown,
            .focus = onFocus,
            .blur = onBlur,
            .mouse_down = onMouse,
            .mouse_move = onMouse,
            .wheel = onMouse,
        });
        _ = try parent.appendChild(root);
        self.element = root.retain();
    }

    fn update(self: *FilterWidget) !void {
        if (!self.pending_focus and !self.hasFocus()) return;
        const where = self.placement orelse return;
        const width = where.content.w.snap();
        const show_controls = width >= css.indent + 20;
        const badge_width = @import("../../../../base/browser/ui/domText.zig").textCellWidth(self.badge_text.items);
        const available = width -| css.indent -| @as(usize, if (show_controls) 13 else 0);
        const show_badge = badge_width > 0 and width >= css.small_width and available > badge_width + 4;
        const field_width = if (show_badge) available - badge_width - 4 else available;
        if (self.element == null) try self.create(where.parent, field_width);
        const root = self.element.?;
        if (root.parent != where.parent) _ = try where.parent.appendChild(root);
        try root.setStyle(.{
            .left = .{ .cells = @floatFromInt(where.content.x.snap() -| where.bounds.x.snap()) },
            .top = .{ .cells = @floatFromInt(where.content.y.snap() -| where.bounds.y.snap()) },
            .width = .{ .cells = @floatFromInt(width) },
            .background = self.input.background,
            .color = self.input.color,
        });
        try self.holder.setStyle(.{ .width = .{ .cells = @floatFromInt(field_width) } });
        try self.badge.setStyle(.{
            .display = if (show_badge) null else .none,
            .left = .{ .cells = @floatFromInt(css.indent + field_width + 1) },
            .width = .{ .cells = @floatFromInt(badge_width + 2) },
            .background = self.badge_background,
            .color = self.badge_foreground,
        });
        if (show_badge) try self.badge.setTextContent(self.badge_text.items);
        try self.controls.setStyle(.{
            .display = if (show_controls) null else .none,
            .left = .{ .cells = @floatFromInt(width -| 11) },
            .width = .{ .cells = 10 },
        });
        try self.input.render(field_width);
        if (self.pending_focus) {
            self.pending_focus = false;
            if (!self.input.currentNode().?.focus()) try root.setStyleField(.display, .none);
        }
    }

    fn from(context: ?*anyopaque) *FilterWidget {
        return @ptrCast(@alignCast(context.?));
    }

    fn onFocus(context: ?*anyopaque, _: *ui.FocusEvent) void {
        from(context).focus_key.set(.{ .boolean = true });
    }

    fn onBlur(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self = from(context);
        self.history_index = null;
        self.focus_key.reset();
        if (self.element) |root| root.setStyleField(.display, .none) catch {};
    }

    fn onChange(context: ?*anyopaque, _: []const u8) void {
        const self = from(context);
        self.history_index = null;
        self.input.render(self.input.last_width) catch {};
        const task = &self.delayed_filter_update;
        task.context = self;
        task.schedule(@import("../../../../base/common/async.zig").nowMs(task.queue.?.workerIo()) + delay_ms);
    }

    fn onDidInputChange(context: *anyopaque, _: i64, _: bool) bool {
        const self: *FilterWidget = @ptrCast(@alignCast(context));
        const value = self.getFilterText();
        if (self.history_index == null) self.addToHistory(value) catch {};
        self.on_did_change_filter_text.fire(value) catch {};
        return true;
    }

    fn onAccept(context: ?*anyopaque) void {
        const self = from(context);
        self.on_did_accept_filter_text.fire({}) catch {};
    }

    fn onEscape(context: ?*anyopaque) void {
        from(context).clearFilterText() catch {};
        onAccept(context);
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self = from(context);
        if (event.kind != .move or self.input.mouse_selecting) self.input.render(self.input.last_width) catch {};
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self = from(context);
        if (event.default_prevented) {
            // InputBox also handles caret moves without a value change.
            if (self.hasFocus()) self.input.render(self.input.last_width) catch {};
            return;
        }
        if (event.mods.ctrl or event.mods.alt) return;
        if (event.key != .up and event.key != .down) return;
        self.navigateFilterHistory(if (event.key == .up) -1 else 1) catch {};
        event.stopPropagation();
        event.preventDefault();
    }

    pub fn addToHistory(self: *FilterWidget, text: []const u8) !void {
        if (text.len == 0) return;
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        var index: usize = 0;
        while (index < self.history.items.len) {
            if (std.mem.eql(u8, self.history.items[index], text)) {
                const removed = self.history.orderedRemove(index);
                self.allocator.free(removed);
            } else {
                index += 1;
            }
        }
        try self.history.append(copy);
        while (self.history.items.len > 100) {
            const removed = self.history.orderedRemove(0);
            self.allocator.free(removed);
        }
    }

    fn navigateFilterHistory(self: *FilterWidget, delta: isize) !void {
        if (self.history.items.len == 0) return;
        if (delta < 0) {
            if (self.history_index) |index| {
                self.history_index = if (index > 0) index - 1 else 0;
            } else if (self.getFilterText().len > 0) {
                try self.addToHistory(self.getFilterText());
                if (self.history.items.len < 2) return;
                self.history_index = self.history.items.len - 2;
            } else {
                self.history_index = self.history.items.len - 1;
            }
            if (self.history_index) |index| try self.setFilterText(self.history.items[index]);
        } else if (self.history_index) |index| {
            if (index + 1 < self.history.items.len) {
                self.history_index = index + 1;
                try self.setFilterText(self.history.items[index + 1]);
            } else {
                self.history_index = null;
                try self.setFilterText("");
            }
        }
    }
};
