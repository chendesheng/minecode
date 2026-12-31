// Port of the portable state in
// `src/vs/workbench/browser/parts/activitybar/activitybarPart.ts`.
//
// The browser part is a DOM view with menu/action/composite-bar services. The
// terminal port keeps the activity entries, their order and visibility, the
// active container, compact sizing and the change event. Rendering, hit
// testing and the terminal glyph/color mapping live in this file.
//
// Terminal adaptation: dimensions are whole cells instead of CSS pixels. The
// compact mode narrows the rail by one cell; the floating-panel pixel margins
// have no terminal equivalent and are not ported.

const std = @import("std");
const Allocator = std.mem.Allocator;
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");

/// Upstream activity entries are view containers with an icon and an action.
/// The terminal keeps the ThemeIcon plus the plain-mode fallback; the renderer
/// resolves the Nerd Font glyph before measuring the rail slot.
const ViewContainerActivityAction = @import("../paneCompositeBar.zig").ViewContainerActivityAction;

pub const Activity = struct {
    id: []const u8,
    name: []const u8,
    icon: ?terminal_icon.Icon = null,
    order: usize = 0,
    visible: bool = true,
    activity_action: ?*ViewContainerActivityAction = null,
};

const context_menu_service = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const PaneService = @import("../../../services/panecomposite/browser/panecomposite.zig").IPaneCompositePartService;
const GlobalActivityActionViewItem = @import("../globalCompositeBar.zig").GlobalActivityActionViewItem;
const Part = @import("../../part.zig").Part;
const config_keys = @import("../../../../platform/configuration/common/configuration.zig");
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

pub const ActivityBarPart = struct {
    base: Part,
    allocator: Allocator,
    activities: std.ArrayList(Activity),
    active_id: ?[]const u8 = null,
    visible: bool = false,
    compact: bool = false,
    panes: ?PaneService = null,
    manage: ?GlobalActivityActionViewItem = null,
    activity_source: ?ViewContainerActivityAction.Source = null,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    sidebar_focused: bool = false,
    dom_root: ?*ui.Node = null,
    dom_doc: ?*ui.Document = null,
    dom_dirty: bool = true,
    dom_active: usize = 0,
    dom_focused: bool = false,
    dom_palette: ?*const theme_colors_mod.ThemeColors = null,
    dom_width: usize = 0,
    dom_height: usize = 0,
    dom_overflow: bool = false,
    dom_visible: bool = false,

    /// Upstream `ACTIVITYBAR_WIDTH` is 48 px; the terminal rail is 3 cells.
    pub const default_width: usize = 3;
    /// Upstream compact width is 36 px; the terminal compact rail is 2 cells.
    pub const compact_width: usize = 2;

    pub fn init(allocator: Allocator) ActivityBarPart {
        var part = ActivityBarPart{
            .base = Part.init(allocator, .activitybar, ActivityBarPart),
            .allocator = allocator,
            .activities = .empty,
        };
        part.base.layout_contents = layoutContents;
        return part;
    }

    pub fn attachWindow(self: *ActivityBarPart, window: *ui.Window, service: *ActivityService) !void {
        self.unbindActivities();
        errdefer self.unbindActivities();
        const source = ViewContainerActivityAction.Source{ .service = service, .context = self, .changed = onActivityChanged };
        self.activity_source = source;
        for (self.activities.items) |*item| {
            item.activity_action = try ViewContainerActivityAction.create(self.allocator, item.id, source);
        }
        self.base.ui_window = window;
        self.markDirty();
    }

    fn unbindActivities(self: *ActivityBarPart) void {
        for (self.activities.items) |*item| {
            if (item.activity_action) |action| action.deinit();
            item.activity_action = null;
        }
        self.activity_source = null;
    }

    fn onActivityChanged(context: *anyopaque) void {
        const self: *ActivityBarPart = @ptrCast(@alignCast(context));
        self.markDirty();
    }

    pub fn setThemeColors(self: *ActivityBarPart, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        self.markDirty();
    }

    pub fn setSidebarFocused(self: *ActivityBarPart, focused: bool) void {
        if (self.sidebar_focused == focused) return;
        self.sidebar_focused = focused;
        self.renderNow();
    }

    fn layoutContents(base: *Part) void {
        const self: *ActivityBarPart = @fieldParentPtr("base", base);
        self.renderNow();
    }

    fn renderNow(self: *ActivityBarPart) void {
        const parent = self.base.parent orelse return;
        const bounds = self.base.bounds orelse return;
        renderDom(self, parent.ownerDocument(), bounds, self.activeIndex() orelse 0, self.sidebar_focused, self.theme) catch return;
        if (self.base.ui_window) |window| window.requestPresentation();
    }

    pub fn deinit(self: *ActivityBarPart) void {
        self.unbindActivities();
        if (self.dom_root) |root| {
            if (self.dom_doc != null) root.remove();
        }
        self.dom_root = null;
        self.dom_doc = null;
        self.base.deinit();
        self.activities.deinit(self.allocator);
    }

    pub fn focus(self: *ActivityBarPart) bool {
        if (!self.visible or !self.dom_visible) return false;
        const root = self.dom_root orelse return false;
        const first = root.firstChild() orelse return false;
        return first.focus();
    }

    // BaseActionViewItem.render suppresses the default press and activates
    // only on click. The document matches the pressed and released controls.
    fn onMouseDown(_: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.button != .left) return;
        event.preventDefault();
        event.stopPropagation();
    }

    fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        event.preventDefault();
        event.stopPropagation();
        const self: *ActivityBarPart = @ptrCast(@alignCast(context.?));
        self.activate(event.current_target.?, .mouse(event));
    }

    fn activate(self: *ActivityBarPart, node: *ui.Node, anchor: context_menu_service.Anchor) void {
        const panes = self.panes orelse return;
        if (node.getAttribute("data-activity")) |id| {
            // Services can retain the registered ID beyond the lifetime of
            // this DOM attribute (e.g. when rebuilding the active row).
            for (self.activities.items) |activity| {
                if (!activity.visible or !std.mem.eql(u8, activity.id, id)) continue;
                _ = panes.openPaneComposite(activity.id, .sidebar, true) catch {};
                return;
            }
        } else if (self.manage) |manage| {
            self.showOverflowMenu(self.dom_root.?.boundingRect(), panes, manage.menus, anchor) catch {};
        }
    }

    // ActionBar and ActivitybarPart.registerKeyboardNavigationListeners.
    // Terminals deliver keydown only, including for Enter and Space.
    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.mods.ctrl or event.mods.alt or event.mods.shift) return;
        const self: *ActivityBarPart = @ptrCast(@alignCast(context.?));
        const node = event.current_target.?;
        const root = node.parent orelse return;
        const destination = switch (event.key) {
            .up, .left => node.previousSibling(),
            .down, .right => node.nextSibling(),
            .home => root.firstChild(),
            .end => root.lastChild(),
            .enter => null,
            .char => |ch| if (ch == ' ') null else return,
            else => return,
        };
        if (destination) |target| {
            _ = target.focus();
        } else if (event.key == .enter or event.key == .char) {
            if (node.tag() != .button) return; // Manage has its own listener.
            self.activate(node, .rect(node.boundingRect(), false));
        } else return;
        event.preventDefault();
        event.stopPropagation();
    }

    /// CompositeBar.getOverflowingComposites: the terminal rail's final cell
    /// reserves the overflow action when not all visible activities fit.
    pub fn showOverflowMenu(self: *ActivityBarPart, rect: ui.Rect, panes: @import("../../../services/panecomposite/browser/panecomposite.zig").IPaneCompositePartService, context_menu: @import("../../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService, anchor: @import("../../../../platform/contextview/browser/contextMenuService.zig").Anchor) !void {
        if (!overflowVisible(self, rect)) return;
        const shown = visibleCapacity(rect) -| 1;
        const Menu = @import("../../../../platform/contextview/browser/contextMenuService.zig").Menu;
        const menu = try Menu.init(self.allocator, panes, struct {
            fn run(service: *@TypeOf(panes), id: []const u8) !void {
                _ = try service.openPaneComposite(id, .sidebar, true);
            }
        }.run);
        errdefer menu.deinit();
        const arena = menu.arena.allocator();
        var visible_index: usize = 0;
        for (self.activities.items) |activity| {
            if (!activity.visible) continue;
            defer visible_index += 1;
            if (visible_index < shown) continue;
            try menu.add(try arena.dupe(u8, activity.id), .{ .label = try arena.dupe(u8, activity.name), .type = .radio, .checked = std.mem.eql(u8, self.active_id orelse "", activity.id) });
        }
        try context_menu.showContextMenu(menu, anchor);
    }

    pub fn width(self: *const ActivityBarPart) usize {
        return if (self.compact) compact_width else default_width;
    }

    pub fn minimumWidth(self: *const ActivityBarPart) usize {
        return self.width();
    }

    pub fn maximumWidth(self: *const ActivityBarPart) usize {
        return self.width();
    }

    pub fn minimumHeight(_: *const ActivityBarPart) usize {
        return 0;
    }

    pub fn maximumHeight(_: *const ActivityBarPart) usize {
        return std.math.maxInt(usize);
    }

    /// Marks the retained DOM stale after a model/theme change.
    pub fn markDirty(self: *ActivityBarPart) void {
        self.dom_dirty = true;
        self.renderNow();
    }

    pub fn setVisible(self: *ActivityBarPart, visible: bool) !void {
        if (self.visible == visible) return;
        self.visible = visible;
        self.dom_dirty = true;
        self.renderNow();
        try self.base.setVisible(visible);
        try self.base.fireChange();
    }

    pub fn bindConfiguration(self: *ActivityBarPart, binding: config_keys.IConfigurationService, workspace: *const WorkspaceContextService) !void {
        const key = @import("../../../services/layout/browser/layoutService.zig").LayoutSettings.activity_bar_compact;
        try self.base.bindSettings(binding, workspace, ActivityBarPart, &.{key}, struct {
            fn apply(part: *ActivityBarPart, config: anytype, root: ?[]const u8) !void {
                const value = config.getValueWithOverrides(key, .{ .resource = root });
                try part.setCompact(if (value != null and value.?.* == .bool) value.?.bool else false);
            }
        }.apply);
    }

    pub fn setCompact(self: *ActivityBarPart, compact: bool) !void {
        if (self.compact == compact) return;
        self.compact = compact;
        self.dom_dirty = true;
        self.renderNow();
        try self.base.fireChange();
    }

    pub fn addActivity(self: *ActivityBarPart, activity: Activity) !void {
        self.dom_dirty = true;
        for (self.activities.items, 0..) |*existing, index| {
            if (std.mem.eql(u8, existing.id, activity.id)) {
                const action = existing.activity_action;
                existing.* = activity;
                existing.activity_action = action;
                if (action) |attached| attached.id = activity.id;
                if (self.active_id == null and activity.visible) self.active_id = activity.id;
                self.renderNow();
                try self.base.fireChange();
                _ = index;
                return;
            }
        }
        var insert_at: usize = 0;
        while (insert_at < self.activities.items.len and self.activities.items[insert_at].order <= activity.order) {
            insert_at += 1;
        }
        try self.activities.ensureUnusedCapacity(self.allocator, 1);
        var item = activity;
        item.activity_action = if (self.activity_source) |source| try ViewContainerActivityAction.create(self.allocator, activity.id, source) else null;
        self.activities.insertAssumeCapacity(insert_at, item);
        if (self.active_id == null and activity.visible) self.active_id = activity.id;
        self.renderNow();
        try self.base.fireChange();
    }

    pub fn removeActivity(self: *ActivityBarPart, id: []const u8) !void {
        self.dom_dirty = true;
        for (self.activities.items, 0..) |activity, index| {
            if (!std.mem.eql(u8, activity.id, id)) continue;
            if (activity.activity_action) |action| action.deinit();
            _ = self.activities.orderedRemove(index);
            if (self.active_id != null and std.mem.eql(u8, self.active_id.?, id)) {
                self.active_id = self.firstVisibleId();
            }
            self.renderNow();
            try self.base.fireChange();
            return;
        }
    }

    pub fn count(self: *const ActivityBarPart) usize {
        return self.activities.items.len;
    }

    /// Visible activities in declaration/order order.
    pub fn visibleActivities(self: *const ActivityBarPart, allocator: Allocator) ![]Activity {
        var result: std.ArrayList(Activity) = .empty;
        errdefer result.deinit(allocator);
        for (self.activities.items) |activity| {
            if (activity.visible) try result.append(allocator, activity);
        }
        return result.toOwnedSlice(allocator);
    }

    /// Port of `ActivitybarPart.getVisiblePaneCompositeIds`: the rail's
    /// composite bar entries in visual order.
    pub fn getVisiblePaneCompositeIds(self: *const ActivityBarPart, allocator: Allocator) ![][]const u8 {
        var ids: std.ArrayList([]const u8) = .empty;
        errdefer ids.deinit(allocator);
        for (self.activities.items) |activity| {
            if (activity.visible) try ids.append(allocator, activity.id);
        }
        return ids.toOwnedSlice(allocator);
    }

    /// Port of `ActivitybarPart.getPinnedPaneCompositeIds`. The terminal rail
    /// has no pin/unpin UI, so every visible entry is pinned.
    pub fn getPinnedPaneCompositeIds(self: *const ActivityBarPart, allocator: Allocator) ![][]const u8 {
        return self.getVisiblePaneCompositeIds(allocator);
    }

    /// Port of `ActivitybarPart.getPaneCompositeIds`.
    pub fn getPaneCompositeIds(self: *const ActivityBarPart, allocator: Allocator) ![][]const u8 {
        const ids = try allocator.alloc([]const u8, self.activities.items.len);
        errdefer allocator.free(ids);
        for (self.activities.items, 0..) |activity, index| ids[index] = activity.id;
        return ids;
    }

    pub fn setActive(self: *ActivityBarPart, id: []const u8) !bool {
        self.dom_dirty = true;
        for (self.activities.items) |activity| {
            if (!std.mem.eql(u8, activity.id, id) or !activity.visible) continue;
            self.active_id = activity.id;
            self.renderNow();
            try self.base.fireChange();
            return true;
        }
        return false;
    }

    pub fn activeIndex(self: *const ActivityBarPart) ?usize {
        const active = self.active_id orelse return null;
        var visible_index: usize = 0;
        for (self.activities.items) |activity| {
            if (!activity.visible) continue;
            if (std.mem.eql(u8, activity.id, active)) return visible_index;
            visible_index += 1;
        }
        return null;
    }

    pub fn next(self: *const ActivityBarPart, current: usize, delta: isize) usize {
        const total: isize = @intCast(self.visibleCount());
        if (total == 0) return 0;
        return @intCast(@mod(@as(isize, @intCast(current)) + delta, total));
    }

    pub fn activityAtVisibleIndex(self: *const ActivityBarPart, index: usize) ?Activity {
        var visible_index: usize = 0;
        for (self.activities.items) |activity| {
            if (!activity.visible) continue;
            if (visible_index == index) return activity;
            visible_index += 1;
        }
        return null;
    }

    fn visibleCount(self: *const ActivityBarPart) usize {
        var total: usize = 0;
        for (self.activities.items) |activity| {
            if (activity.visible) total += 1;
        }
        return total;
    }

    fn firstVisibleId(self: *const ActivityBarPart) ?[]const u8 {
        for (self.activities.items) |activity| {
            if (activity.visible) return activity.id;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Terminal activity-bar view
//
// Upstream `ActivitybarPart` owns both the part container and the DOM view;
// this port keeps the model above and maps it to terminal cells here. Badges
// are terminal-adapted: a single digit is painted as a Unicode superscript in
// the rightmost rail cell; a multi-character numeric badge becomes a dot
// because a single digit next to the sidebar reads like adjacent panel text.
// ---------------------------------------------------------------------------

const ui = @import("ui");
const theme_colors_mod = @import("../../themeColors.zig");
const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;

// Upstream has no Settings view container: the gear at the bottom of the
// activity bar is the `workbench.actions.manage` global action, whose menu
// opens the Settings editor as an editor tab. The port therefore registers only
// the view containers it actually hosts.
pub const default_activities = [_]Activity{
    // Explorer's file/folder artwork is outside the icon inventory; keep the
    // current Nerd Font folder for `nerd` and use the plain initial for `plain`.
    .{ .id = "explorer", .name = "Explorer", .icon = .{ .theme_icon = codicons.Codicon.files, .fallback = "E", .nerd = "\u{f07b}" }, .order = 1 },
    .{ .id = "search", .name = "Search", .icon = terminal_icon.codicon(codicons.Codicon.search, "F"), .order = 2 },
    .{ .id = "scm", .name = "Source Control", .icon = terminal_icon.codicon(codicons.Codicon.sourceControl, "G"), .order = 3 },
    .{ .id = "extensions", .name = "Extensions", .icon = terminal_icon.codicon(codicons.Codicon.extensions, "X"), .order = 4 },
};

/// The visible activity at a terminal row. Rows start under the top padding
/// row, matching the painted layout.
pub fn visibleCapacity(rect: ui.Rect) usize {
    const height = rect.h.snap();
    return height -| 1;
}

pub fn overflowVisible(part: *const ActivityBarPart, rect: ui.Rect) bool {
    return part.visibleCount() > visibleCapacity(rect);
}

/// The manage gear sits one row above the rail's bottom edge, leaving a
/// one-cell gap there, when the activity list does not use the bottom rows for
/// the overflow entry. A rail with only one free row keeps the gear at the
/// bottom; upstream renders it as a separate global action at the bottom of
/// the Activity Bar.
pub fn gearRow(part: *const ActivityBarPart, rect: ui.Rect) ?usize {
    if (!part.visible) return null;
    if (overflowVisible(part, rect)) return null;
    const capacity = visibleCapacity(rect);
    const count = part.visibleCount();
    if (count +| 2 <= capacity) return rect.y.snap() + rect.h.snap() - 2;
    if (count +| 1 <= capacity) return rect.y.snap() + rect.h.snap() - 1;
    return null;
}

pub fn gearVisible(part: *const ActivityBarPart, rect: ui.Rect) bool {
    return gearRow(part, rect) != null;
}

/// Drag targets use the same action element as clicks. A clipped or
/// covered item cannot receive a drop through the element above it.
pub fn actionAt(part: *const ActivityBarPart, x: usize, y: usize) ?*ui.Node {
    const root = part.dom_root orelse return null;
    const window = root.ownerDocument().defaultView() orelse return null;
    var node = (window.elementFromPoint(x, y) catch return null) orelse return null;
    if (!root.contains(node)) return null;
    while (node != root) : (node = node.parent orelse return null) {
        if (node.getAttribute("data-activity") != null) return node;
    }
    return null;
}

pub fn renderDom(
    part: *ActivityBarPart,
    doc: *ui.Document,
    rect: ui.Rect,
    active: usize,
    focused: bool,
    palette: ?*const theme_colors_mod.ThemeColors,
) !void {
    const container = part.base.parent orelse return;
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (!part.visible or width == 0 or height == 0) {
        if (part.dom_root) |root| {
            if (part.dom_doc == doc and part.dom_visible) {
                var style = root.style();
                style.display = .none;
                try root.setStyle(style);
                part.dom_visible = false;
            }
        }
        return;
    }

    if (part.dom_doc != doc) {
        if (part.dom_root) |root| {
            if (part.dom_doc != null) root.remove();
        }
        part.dom_root = null;
        part.dom_doc = doc;
        part.dom_dirty = true;
    }
    if (part.dom_root == null) {
        const root = try doc.createElement(.div);
        _ = try container.appendChild(root);
        part.dom_root = root;
        part.dom_dirty = true;
    }
    const root = part.dom_root.?;

    const colors = activityColors(palette);
    const overflow = overflowVisible(part, rect);
    if (part.dom_dirty or
        active != part.dom_active or
        focused != part.dom_focused or
        palette != part.dom_palette or
        width != part.dom_width or
        height != part.dom_height or
        overflow != part.dom_overflow)
    {
        const is_gui = doc.viewport.mode == .gui;
        const rail_border = if (palette) |p| p.colorOr("activityBar.border", p.colorOr("sideBar.border", .{ .r = 43, .g = 43, .b = 43 })) else ui.Color{ .r = 43, .g = 43, .b = 43 };
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .border = if (is_gui) .{ .right = 1 } else null,
            .border_style = if (is_gui) .single else null,
            .border_color = if (is_gui) rail_border else null,
            .background = colors.background,
            .overflow = .hidden,
            .display = .block,
        });
        // Preserve keyboard focus across badge, theme and size changes.
        const previous = doc.focusedElement();
        const restore = if (root.contains(previous)) previous.?.retain() else null;
        defer if (restore) |node| node.release();
        root.clearChildren();
        try buildActivityRows(part, doc, root, rect, active, focused, colors, palette, overflow);
        if (restore) |old| {
            var child = root.firstChild();
            while (child) |node| : (child = node.nextSibling()) {
                if (old.getAttribute("data-activity")) |id| {
                    if (!std.mem.eql(u8, id, node.getAttribute("data-activity") orelse continue)) continue;
                } else if (node.tag() != old.tag() or node.getAttribute("data-activity") != null) continue;
                _ = node.focus();
                break;
            }
        }
        part.dom_dirty = false;
        part.dom_active = active;
        part.dom_focused = focused;
        part.dom_palette = palette;
        part.dom_width = width;
        part.dom_height = height;
        part.dom_overflow = overflow;
        part.dom_visible = true;
    } else if (!part.dom_visible) {
        var style = root.style();
        style.display = .block;
        try root.setStyle(style);
        part.dom_visible = true;
    }
}

const ActivityColors = struct {
    background: ui.Color,
    foreground: ui.Color,
    active_background: ui.Color,
    active_foreground: ui.Color,
    badge_foreground: ui.Color,
};

fn activityColors(palette: ?*const theme_colors_mod.ThemeColors) ActivityColors {
    if (palette) |colors| {
        return .{
            .background = colors.color("activityBar.background", .{ 30, 30, 33 }),
            .foreground = colors.color("activityBar.inactiveForeground", .{ 130, 130, 135 }),
            .active_background = colors.color("activityBar.activeBackground", .{ 45, 45, 50 }),
            .active_foreground = colors.color("activityBar.foreground", .{ 245, 245, 245 }),
            .badge_foreground = colors.color("activityBarBadge.foreground", .{ 250, 200, 80 }),
        };
    }
    return .{
        .background = .{ .r = 30, .g = 30, .b = 33 },
        .foreground = .{ .r = 130, .g = 130, .b = 135 },
        .active_background = .{ .r = 45, .g = 45, .b = 50 },
        .active_foreground = .{ .r = 245, .g = 245, .b = 245 },
        .badge_foreground = .{ .r = 250, .g = 200, .b = 80 },
    };
}

/// SidebarPart.createCompositeBar uses the same activity actions with
/// a horizontal orientation. Each listener navigates its own DOM siblings.
pub fn bindAction(part: *ActivityBarPart, node: *ui.Node) !void {
    try node.addEventListener(.{
        .context = part,
        .mouse_down = ActivityBarPart.onMouseDown,
        .click = ActivityBarPart.onClick,
        .key_down = ActivityBarPart.onKeyDown,
    });
}

fn appendAction(part: *ActivityBarPart, root: *ui.Node, row: usize, width: usize, label: []const u8, manage: bool, background: ?ui.Color) !*ui.Node {
    const node = try root.ownerDocument().createElement(if (manage) .div else .button);
    _ = try root.appendChild(node);
    try node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(row) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .background = background,
        .pointer = .pointer,
    });
    node.setFocusable(true);
    try node.setTabIndex(-1);
    try node.setAttribute("aria-label", label);
    if (manage) {
        if (part.manage) |*action| try action.render(node);
        try node.addEventListener(.{ .context = part, .key_down = ActivityBarPart.onKeyDown });
    } else {
        try bindAction(part, node);
    }
    return node;
}

fn buildActivityRows(
    part: *ActivityBarPart,
    doc: *ui.Document,
    root: *ui.Node,
    rect: ui.Rect,
    active: usize,
    focused: bool,
    colors: ActivityColors,
    palette: ?*const theme_colors_mod.ThemeColors,
    overflow: bool,
) !void {
    const width = rect.w.snap();
    const height = rect.h.snap();
    const capacity = visibleCapacity(rect);
    const entry_capacity = if (overflow) capacity -| 1 else capacity;
    var visible_index: usize = 0;
    for (part.activities.items) |activity| {
        if (!activity.visible) continue;
        if (visible_index >= entry_capacity) break;
        const row = 1 + visible_index;
        const is_active = visible_index == active;
        const action = try appendAction(part, root, row, width, activity.name, false, if (is_active) colors.active_background else null);
        try action.setAttribute("data-activity", activity.id);
        try action.setAttribute("aria-pressed", if (is_active) "true" else "false");
        const foreground = if (is_active) colors.active_foreground else colors.foreground;
        const background = if (is_active) colors.active_background else colors.background;
        const glyph = if (activity.icon) |icon|
            (if (palette) |colors_palette| colors_palette.icon(icon) else icon.fallback)
        else
            "?";
        const svg_glyph = if (activity.icon) |icon|
            terminal_icon.codiconText(icon) orelse glyph
        else
            glyph;
        if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, svg_glyph)) {
            try appendSvgCentered(doc, action, svg_glyph, foreground, 16);
        } else {
            try appendGlyph(
                doc,
                action,
                (width -| doc.measureText(glyph)) / 2,
                0,
                glyph,
                foreground,
                background,
                false,
                if (is_active) null else colors.active_foreground,
            );
        }
        if (activity.activity_action) |activity_action| {
            const description = activity_action.description.items;
            if (description.len > 0 and width > 0) {
                try appendGlyph(
                    doc,
                    action,
                    width - 1,
                    0,
                    badgeText(description, palette),
                    colors.badge_foreground,
                    background,
                    true,
                    null,
                );
            }
        }
        if (is_active and doc.viewport.mode == .gui) {
            const active_border = if (palette) |p| p.colorOr("activityBar.activeBorder", colors.active_foreground) else colors.active_foreground;
            var action_style = action.style();
            action_style.border = .{ .left = 2 };
            action_style.border_style = .single;
            action_style.border_color = active_border;
            try action.setStyle(action_style);
        } else if (focused and is_active) {
            try appendGlyph(doc, action, 0, 0, "\u{258E}", colors.active_foreground, colors.active_background, false, null);
        }
        visible_index += 1;
    }

    if (overflow and capacity > 0) {
        const row = height - 1;
        const overflow_icon = terminal_icon.codicon(codicons.Codicon.ellipsis, "…");
        const overflow_text = if (palette) |colors_palette| colors_palette.icon(overflow_icon) else overflow_icon.fallback;
        const action = try appendAction(part, root, row, width, "More", false, null);
        const svg_text = terminal_icon.codiconText(overflow_icon) orelse overflow_text;
        if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, svg_text)) {
            try appendSvgCentered(doc, action, svg_text, colors.foreground, 16);
        } else {
            try appendGlyph(
                doc,
                action,
                (width -| doc.measureText(overflow_text)) / 2,
                0,
                overflow_text,
                colors.foreground,
                colors.background,
                false,
                null,
            );
        }
    }
    if (gearRow(part, rect)) |gear_row| {
        const gear_icon = terminal_icon.codicon(codicons.Codicon.gear, "⚙");
        const gear_text = if (palette) |colors_palette| colors_palette.icon(gear_icon) else gear_icon.fallback;
        const action = try appendAction(part, root, gear_row - rect.y.snap(), width, "Manage", true, null);
        const svg_text = terminal_icon.codiconText(gear_icon) orelse gear_text;
        if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, svg_text)) {
            try appendSvgCentered(doc, action, svg_text, colors.foreground, 16);
        } else {
            try appendGlyph(
                doc,
                action,
                (width -| doc.measureText(gear_text)) / 2,
                0,
                gear_text,
                colors.foreground,
                colors.background,
                false,
                colors.active_foreground,
            );
        }
    }
}

fn appendSvgCentered(doc: *ui.Document, parent: *ui.Node, glyph: []const u8, color: ui.Color, icon_px: f32) !void {
    const holder = try doc.createElement(.span);
    try holder.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .display = .flex,
        .align_items = .center,
        .justify_content = .center,
        .pointer_events = .none,
    });
    if (!try ui.Icon.appendSvg(holder, glyph, color, icon_px)) {
        _ = try holder.appendText(glyph);
    }
    _ = try parent.appendChild(holder);
}

fn appendGlyph(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    glyph: []const u8,
    foreground: ui.Color,
    background: ui.Color,
    bold: bool,
    hover_foreground: ?ui.Color,
) !void {
    if (glyph.len == 0) return;
    const measured = doc.measureText(glyph);
    const span = try doc.createElement(.span);
    try span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .height = .{ .cells = 1 },
        .width = .{ .cells = @floatFromInt(measured) },
        .white_space = .nowrap,
        .color = foreground,
        .background = background,
        .pointer = .pointer,
    });
    if (hover_foreground) |color| try span.setHoverStyle(.{ .color = color });
    const text = try doc.createText(glyph);
    try text.setStyle(.{ .bold = bold });
    _ = try span.appendChild(text);
    _ = try parent.appendChild(span);
}

/// Superscript digits: U+2070 and U+2074..U+2079 from the Superscripts and
/// Subscripts block, plus U+00B9..U+00B3 from Latin-1. A single count digit is
/// painted smaller so it reads as a badge beside the icon.
const superscript_digits = [10][]const u8{
    "\u{2070}", "\u{00b9}", "\u{00b2}", "\u{00b3}", "\u{2074}",
    "\u{2075}", "\u{2076}", "\u{2077}", "\u{2078}", "\u{2079}",
};

/// Badge text shared with the side bar composite bar. A badge shows the count
/// as a superscript digit for one digit, the first character for a non-numeric
/// description, and the multi-digit marker otherwise. The marker is the
/// codicon in Nerd Font mode and `•` in plain mode.
pub fn badgeText(description: []const u8, palette: ?*const theme_colors_mod.ThemeColors) []const u8 {
    if (description.len <= 1) {
        if (description.len == 1 and std.ascii.isDigit(description[0])) return superscript_digits[description[0] - '0'];
        return description;
    }
    for (description) |character| {
        if (!std.ascii.isDigit(character)) return description[0..1];
    }
    const marker = terminal_icon.codicon(codicons.Codicon.circleSmallFilled, "•");
    return if (palette) |colors| colors.icon(marker) else marker.fallback;
}

test "activityBar: hit testing and cycling use the ported model" {
    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 3, .rows = 10 });
    defer surface.deinit();
    const doc = surface.document();
    doc.setRoot(try doc.createElement(.div));
    var part = ActivityBarPart.init(std.testing.allocator);
    defer part.deinit();
    for (default_activities) |activity| try part.addActivity(activity);
    try part.setVisible(true);

    const rect = ui.Rect.fromFloats(0, 0, 3, 10);
    part.base.parent = doc.root;
    try renderDom(&part, doc, rect, 0, false, null);
    for (default_activities, 1..) |activity, y| {
        try std.testing.expectEqualStrings(activity.id, actionAt(&part, 1, y).?.getAttribute("data-activity").?);
    }
    try std.testing.expect(actionAt(&part, 1, 5) == null);
    try std.testing.expect(actionAt(&part, 3, 1) == null);
    try std.testing.expectEqual(@as(usize, 3), part.next(2, 1));
    try std.testing.expectEqual(@as(usize, 3), part.next(0, -1));
}

test "activityBar: draws the active entry from the model" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 3, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 4 },
    });
    doc.setRoot(root);

    var service = ActivityService.init(allocator);
    defer service.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var part = ActivityBarPart.init(allocator);
    defer part.deinit();
    for (default_activities) |activity| try part.addActivity(activity);
    try part.setVisible(true);
    try part.base.create(root);
    part.base.layout(3, 4, 0, 0);
    try part.attachWindow(&surface, &service);
    try std.testing.expect(try part.setActive("search"));
    part.setSidebarFocused(true);

    try surface.render(&output.writer, .{});
    try std.testing.expectEqual(@as(u32, 'F'), surface.grid().cluster[surface.grid().index(1, 2)]);
    try std.testing.expectEqual(@as(u32, '▎'), surface.grid().cluster[surface.grid().index(0, 2)]);

    const retained = part.dom_root.?;
    try std.testing.expectEqual(part.count(), service.on_did_change_activity.listenerCount());
    try service.showViewContainerActivity("unrelated", .{ .id = "other", .badge = .{ .description = "2" } });
    try std.testing.expect(!part.dom_dirty);
    try service.showViewContainerActivity("search", .{
        .id = "search.results",
        .badge = .{ .description = "4" },
    });
    try surface.render(&output.writer, .{});
    try std.testing.expectEqual(@as(u32, 0x2074), surface.grid().cluster[surface.grid().index(2, 2)]);
    try service.setViewContainerActivity("search", .{
        .id = "search.results",
        .badge = .{ .description = "572" },
    });
    try surface.render(&output.writer, .{});
    try std.testing.expectEqual(retained, part.dom_root.?);
    try std.testing.expectEqual(@as(u32, '•'), surface.grid().cluster[surface.grid().index(2, 2)]);

    const style = retained.style();
    part.base.layout(0, 4, 0, 0);
    try surface.render(&output.writer, .{});
    part.base.layout(3, 4, 0, 0);
    try surface.render(&output.writer, .{});
    try std.testing.expectEqualDeep(style, part.dom_root.?.style());

    try part.attachWindow(&surface, &service);
    try std.testing.expectEqual(part.count(), service.on_did_change_activity.listenerCount());
    try part.removeActivity("search");
    try std.testing.expectEqual(part.count(), service.on_did_change_activity.listenerCount());
    try surface.render(&output.writer, .{});
    service.removeActivity("search", "search.results");
    try std.testing.expect(!part.dom_dirty);
}

test "activityBar: single-digit badges use superscript characters" {
    const digits = "0123456789";
    const expected = [_][]const u8{
        "\u{2070}", "\u{00b9}", "\u{00b2}", "\u{00b3}", "\u{2074}",
        "\u{2075}", "\u{2076}", "\u{2077}", "\u{2078}", "\u{2079}",
    };
    for (digits, expected) |digit, want| {
        const single = [1]u8{digit};
        try std.testing.expectEqualStrings(want, badgeText(&single, null));
    }
    try std.testing.expectEqualStrings("•", badgeText("572", null));
    try std.testing.expectEqualStrings("x", badgeText("xyz", null));
}

test "activityBar: the manage gear uses the activity foreground on hover" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 3, .rows = 7 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 7 },
    });
    doc.setRoot(root);

    var part = ActivityBarPart.init(allocator);
    defer part.deinit();
    for (default_activities) |activity| try part.addActivity(activity);
    try part.setVisible(true);
    part.base.parent = root;

    // Four activities need two free rows for the gear and its bottom gap; a
    // tighter rail keeps the gear at the bottom without the gap.
    try std.testing.expect(gearVisible(&part, ui.Rect.fromFloats(0, 0, 3, 6)));
    try std.testing.expectEqual(@as(?usize, 5), gearRow(&part, ui.Rect.fromFloats(0, 0, 3, 6)));
    const rect = ui.Rect.fromFloats(0, 0, 3, 7);
    try std.testing.expectEqual(@as(?usize, 5), gearRow(&part, rect));
    try renderDom(&part, doc, rect, 0, false, null);
    try surface.paintFrame();
    const colors = activityColors(null);
    const inactive = ui.cell.packColor(colors.foreground);
    const active = ui.cell.packColor(colors.active_foreground);
    const gear_cell = surface.grid().index(1, 5);
    try std.testing.expectEqual(@as(u32, '⚙'), surface.grid().cluster[gear_cell]);
    try std.testing.expectEqual(@as(u32, ' '), surface.grid().cluster[surface.grid().index(1, 6)]);
    try std.testing.expectEqual(inactive, surface.grid().fg[gear_cell]);

    _ = try surface.updateHoverAt(1, 5);
    try surface.paintFrame();
    try std.testing.expectEqual(active, surface.grid().fg[gear_cell]);

    _ = try surface.updateHoverAt(1, 1);
    try surface.paintFrame();
    try std.testing.expectEqual(inactive, surface.grid().fg[gear_cell]);
}

test "activityBar: overflow row lists hidden entries" {
    var part = ActivityBarPart.init(std.testing.allocator);
    var index: usize = 0;
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    while (index < 6) : (index += 1) {
        try part.addActivity(.{ .id = ids[index], .name = "Activity", .icon = .{ .theme_icon = .{ .id = "test" }, .fallback = "A" }, .order = index });
    }
    try part.setVisible(true);
    const rect = ui.Rect.fromFloats(0, 0, 3, 4);
    try std.testing.expect(overflowVisible(&part, rect));
    try std.testing.expectEqual(@as(usize, 3), visibleCapacity(rect));

    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 3, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 3 },
        .height = .{ .cells = 4 },
    });
    doc.setRoot(root);
    part.base.parent = root;
    try renderDom(&part, doc, rect, 0, false, null);
    try surface.paintFrame();
    try std.testing.expectEqual(@as(u32, 0x2026), surface.grid().cluster[surface.grid().index(1, 3)]);
    try std.testing.expect(part.dom_root.?.lastChild().?.contains(try surface.elementFromPoint(1, 3)));
    try std.testing.expect(actionAt(&part, 1, 3) == null);
    try std.testing.expectEqualStrings("b", actionAt(&part, 1, 2).?.getAttribute("data-activity").?);
    part.deinit();
}

// The upstream activity-bar contribution registers the same
// SwitchCompositeViewAction used by the panel.
const actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const SwitchCompositeViewAction = @import("../compositeBarActions.zig").SwitchCompositeViewAction;

pub const switch_sidebar_actions = [_]actions.Action2{
    .{ .command = .{ .id = "workbench.action.previousSideBarView", .title = "Previous Primary Side Bar View", .category = "View" }, .f1 = true, .context = @constCast(&{}), .run_fn = previousSidebar },
    .{ .command = .{ .id = "workbench.action.nextSideBarView", .title = "Next Primary Side Bar View", .category = "View" }, .f1 = true, .context = @constCast(&{}), .run_fn = nextSidebar },
};

fn previousSidebar(_: *anyopaque, accessor: ServicesAccessor) !void {
    try SwitchCompositeViewAction.run(accessor, .sidebar, -1);
}

fn nextSidebar(_: *anyopaque, accessor: ServicesAccessor) !void {
    try SwitchCompositeViewAction.run(accessor, .sidebar, 1);
}
