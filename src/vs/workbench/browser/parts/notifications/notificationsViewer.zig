// Port of `src/vs/workbench/browser/parts/notifications/notificationsViewer.ts`.
//
// Terminal adaptation: the row delegate measures wrapped messages in cells,
// while `NotificationTemplateRenderer` builds the upstream DOM hierarchy
// (details row, main row, source, primary buttons, toolbar actions, progress)
// with native `<button>` and `<a>` controls so terminal pointer activation
// follows the shared control path. Pixel dimensions, managed hover tooltips,
// dropdown menus rendered by `ContextMenuService` and CSS selectors are
// replaced by the terminal cell layout, the host's menu callback and typed
// class records.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const actions_mod = @import("../../../../base/common/actions.zig");
const IAction = actions_mod.IAction;
const ActionChangeEvent = actions_mod.ActionChangeEvent;
const BaseAction = actions_mod.Action;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const notifications = @import("../../../common/notifications.zig");
const Item = notifications.NotificationViewItem;
const Model = notifications.NotificationsModel;
const notifications_actions = @import("./notificationsActions.zig");
const list_css = @import("./media/notificationsList_css.zig");
const actions_css = @import("./media/notificationsActions_css.zig");
const center_css = @import("./media/notificationsCenter_css.zig");
const ThemeColors = @import("../../themeColors.zig").ThemeColors;

pub const message_x = 4;
pub const right_padding = 1;
pub const toolbar_gap = 1;

pub const Action = union(enum) {
    row,
    close,
    toggle,
    configure,
    primary: usize,
    secondary: usize,
    link: usize,
    clear_all,
    hide,
    filter,
    position,
};

pub const Host = struct {
    context: *anyopaque,
    open_link: *const fn (context: *anyopaque, href: []const u8) void,
    configure_item: ?*const fn (context: *anyopaque, item: *Item, node: *ui.Node) void = null,
    header_action: ?*const fn (context: *anyopaque, action: Action, node: *ui.Node) void = null,
    clear_all_enabled: ?*const fn (context: *anyopaque, model: *const Model) bool = null,
};

pub const Sink = struct {
    context: *anyopaque,
    add_hit: *const fn (context: *anyopaque, item: ?*Item, action: Action, bounds: ui.Rect) anyerror!void,
    add_link: *const fn (context: *anyopaque, node: *ui.Node, item: *Item, index: usize, clip: ui.Rect) anyerror!void,
    add_subscription: *const fn (context: *anyopaque, subscription: SignalSubscription) void,
};

pub fn registerSheets(doc: *ui.Document) !void {
    _ = try doc.registerSheet(list_css.sheet);
    _ = try doc.registerSheet(actions_css.sheet);
    _ = try doc.registerSheet(center_css.sheet);
}

pub fn color(theme: ?*const ThemeColors, id: []const u8, fallback: [3]u8) ui.Color {
    return if (theme) |palette| palette.color(id, fallback) else .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
}

pub fn iconText(theme: ?*const ThemeColors, value: icon_presentation.Icon) []const u8 {
    return if (theme) |colors| colors.icon(value) else value.fallback;
}

pub fn rect(x: usize, y: usize, width: usize, height: usize) ui.Rect {
    return ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y), @floatFromInt(width), @floatFromInt(height));
}

fn keyActivates(event: *const ui.KeyEvent) bool {
    return switch (event.key) {
        .enter => true,
        .char => |ch| ch == ' ',
        .text => |text| std.mem.eql(u8, text, " "),
        else => false,
    };
}

fn isChoiceAction(action: IAction) bool {
    return std.mem.startsWith(u8, action.id(), "workbench.dialog.choice.");
}

/// Upstream `NotificationRenderer.renderButtons`: the notification closes when
/// a primary action runs unless the action is a `ChoiceAction` managing its
/// own close decision.
pub fn runPrimaryAction(item: *Item, index: usize) void {
    if (index >= item.actions.primary.len) return;
    const action = item.actions.primary[index];
    if (!action.enabled()) return;
    // The action can close the notification (and release its own prompt
    // storage) while executing, so classify it before running it.
    const manages_close = isChoiceAction(action);
    action.execute(null) catch {};
    if (!manages_close and !item.closed) item.close();
}

pub fn runSecondaryAction(item: *Item, index: usize) void {
    if (index >= item.actions.secondary.len) return;
    const action = item.actions.secondary[index];
    if (!action.enabled()) return;
    action.execute(null) catch {};
}

fn toolbarActionCount(item: *const Item) usize {
    var actions: usize = 0;
    if (!item.hasActiveProgress()) actions += 1;
    if (item.canCollapse()) actions += 1;
    if (item.actions.secondary.len != 0) actions += 1;
    return actions;
}

/// Reserve the same message width for the offset helper and renderer.
pub fn computeMessageWidth(item: *const Item, width: usize) usize {
    const actions = toolbarActionCount(item);
    return width -| (message_x + right_padding + actions * (1 + toolbar_gap));
}

fn createMessage(doc: *ui.Document, item: *const Item, width: usize, theme: ?*const ThemeColors) !*ui.Node {
    const message = try doc.createElement(.span);
    try message.addClass(list_css.Class.notification_list_item_message);
    try message.setStyle(.{
        .width = .{ .cells = @floatFromInt(width) },
        .white_space = if (item.expanded) .normal else .nowrap,
        .overflow_wrap = .break_word,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
    });
    for (item.message.linked_text.nodes) |node| {
        const text = try doc.createText(if (node == .text) node.text else node.link.label);
        if (node == .link) {
            try text.setStyle(.{
                .color = color(theme, "notificationLink.foreground", .{ 55, 148, 223 }),
                .underline = true,
                .pointer = .pointer,
            });
        }
        _ = try message.appendChild(text);
    }
    return message;
}

pub fn computePreferredHeight(item: *const Item, width: usize) !usize {
    const available = computeMessageWidth(item, width);
    if (!item.expanded or available == 0) return 1;
    var doc = try ui.Document.init(item.allocator, .{ .cols = available, .rows = 1 });
    defer doc.deinit();
    const message = try createMessage(&doc, item, available, null);
    doc.setRoot(message);
    var tree = try ui.layout.layoutDocument(&doc);
    defer tree.deinit();
    return @max(1, tree.find(message).?.rect.h.snap());
}

pub fn textRows(item: *const Item, width: usize) usize {
    return computePreferredHeight(item, width) catch 1;
}

pub fn rowHeight(item: *const Item, width: usize, base: usize) usize {
    return base + textRows(item, width) - 1 +
        @intFromBool(item.expanded and item.source != null) +
        @intFromBool(item.expanded and item.actions.primary.len != 0) +
        @intFromBool(item.hasActiveProgress());
}

pub fn accessibilityLabel(allocator: Allocator, item: *const Item) ![]u8 {
    const prefix = switch (item.severity) {
        .Error => "Error",
        .Warning => "Warning",
        else => "Info",
    };
    if (item.source) |source| {
        return std.fmt.allocPrint(allocator, "{s}: {s}, source: {s}, notification", .{ prefix, item.message.raw, source });
    }
    return std.fmt.allocPrint(allocator, "{s}: {s}, notification", .{ prefix, item.message.raw });
}

pub const NotificationAccessibilityProvider = struct {
    pub fn getAriaLabel(_: @This(), allocator: Allocator, item: *const Item) ![]u8 {
        return accessibilityLabel(allocator, item);
    }
};

const LinkContext = struct {
    host: ?Host,
    href: []const u8,

    fn open(self: *LinkContext) void {
        const host = self.host orelse return;
        host.open_link(host.context, self.href);
    }

    fn click(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *LinkContext = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.open();
    }

    fn key(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (!keyActivates(event)) return;
        const self: *LinkContext = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.open();
    }
};

fn renderMessage(
    doc: *ui.Document,
    parent: *ui.Node,
    item: *Item,
    width: usize,
    message_rows: usize,
    theme: ?*const ThemeColors,
    bounds: ui.Rect,
    host: ?Host,
    sink: Sink,
) !*ui.Node {
    const arena = doc.arena.allocator();
    const message = try doc.createElement(.span);
    try message.addClass(list_css.Class.notification_list_item_message);
    try message.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = message_x },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(message_rows) },
        .white_space = if (item.expanded) .normal else .nowrap,
        .overflow_wrap = .break_word,
        .overflow = .hidden,
        .text_overflow = .ellipsis,
    });
    _ = try parent.appendChild(message);
    for (item.message.linked_text.nodes, 0..) |node, node_index| {
        switch (node) {
            .text => |value| {
                _ = try message.appendChild(try doc.createText(value));
            },
            .link => |link| {
                const anchor = try doc.createElement(.a);
                const href = try arena.dupe(u8, link.href);
                try anchor.setAttribute("href", href);
                const title = if (link.title) |value|
                    try arena.dupe(u8, value)
                else if (std.mem.startsWith(u8, href, "command:"))
                    try std.fmt.allocPrint(arena, "Click to execute command '{s}'", .{href["command:".len..]})
                else
                    href;
                try anchor.setAttribute("title", title);
                anchor.setFocusable(true);
                try anchor.setStyle(.{
                    .color = color(theme, "notificationLink.foreground", .{ 55, 148, 223 }),
                    .underline = true,
                    .pointer = .pointer,
                });
                _ = try anchor.appendChild(try doc.createText(link.label));
                const ctx = try arena.create(LinkContext);
                ctx.* = .{ .host = host, .href = href };
                try anchor.addEventListener(.{ .context = ctx, .click = LinkContext.click, .key_down = LinkContext.key });
                _ = try message.appendChild(anchor);
                try sink.add_link(sink.context, anchor, item, node_index, rect(bounds.x.snap() + message_x, bounds.y.snap(), width, message_rows));
            },
        }
    }
    return message;
}

const ButtonKind = union(enum) {
    close,
    toggle,
    configure,
    primary: usize,
    header_clear_all,
    header_dnd,
    header_position,
    header_hide,
};

const ButtonContext = struct {
    kind: ButtonKind,
    item: ?*Item = null,
    host: ?Host = null,
    model: ?*const Model = null,
    node: *ui.Node = undefined,
    action: ?IAction = null,

    fn headerEnabled(self: *const ButtonContext) bool {
        switch (self.kind) {
            .header_clear_all => {
                const model = self.model orelse return false;
                if (self.host) |host| if (host.clear_all_enabled) |check| return check(host.context, model);
                if (model.notifications.items.len == 0) return false;
                for (model.notifications.items) |item| if (!item.hasActiveProgress()) return true;
                return false;
            },
            else => return true,
        }
    }

    fn activate(self: *ButtonContext) void {
        switch (self.kind) {
            .close => if (self.item) |item| {
                if (!item.hasActiveProgress()) item.close();
            },
            .toggle => if (self.item) |item| item.toggle(),
            .configure => if (self.item) |item| {
                if (self.host) |host| if (host.configure_item) |configure| configure(host.context, item, self.node);
            },
            .primary => |index| if (self.item) |item| runPrimaryAction(item, index),
            .header_clear_all => {
                if (!self.headerEnabled()) return;
                if (self.host) |host| if (host.header_action) |run| run(host.context, .clear_all, self.node);
            },
            .header_dnd => if (self.host) |host| if (host.header_action) |run| run(host.context, .filter, self.node),
            .header_position => if (self.host) |host| if (host.header_action) |run| run(host.context, .position, self.node),
            .header_hide => if (self.host) |host| if (host.header_action) |run| run(host.context, .hide, self.node),
        }
    }

    fn click(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ButtonContext = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        if (self.action) |action| if (!action.enabled()) return;
        if (!self.headerEnabled()) return;
        self.activate();
    }

    fn key(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *ButtonContext = @ptrCast(@alignCast(context orelse return));
        if (event.key == .escape) {
            event.preventDefault();
            event.stopPropagation();
            self.node.blur();
            return;
        }
        if (!keyActivates(event)) return;
        event.preventDefault();
        event.stopPropagation();
        if (self.action) |action| if (!action.enabled()) return;
        if (!self.headerEnabled()) return;
        self.activate();
    }
};

fn setActionEnabledStyle(node: *ui.Node, enabled: bool) void {
    if (enabled) {
        node.removeClass(list_css.Class.disabled);
    } else {
        node.addClass(list_css.Class.disabled) catch {};
    }
    node.setAttribute("aria-disabled", if (enabled) "false" else "true") catch {};
    node.setTabIndex(0) catch {};
    var style = node.style();
    style.dim = !enabled;
    style.pointer = if (enabled) .pointer else .default;
    node.setStyle(style) catch {};
}

const PrimaryActionState = struct {
    node: *ui.Node,

    fn changed(event: ActionChangeEvent, self: *PrimaryActionState) !void {
        switch (event) {
            .enabled => |enabled| setActionEnabledStyle(self.node, enabled),
            else => {},
        }
    }
};

fn buttonLabelWidth(doc: *ui.Document, label: []const u8) usize {
    return doc.measureText(label) + 2;
}

const PlacedAction = struct {
    action: Action,
    glyph: []const u8,
    aria_label: []const u8,
    kind: ButtonKind,
};

fn addStyledButton(
    doc: *ui.Document,
    parent: *ui.Node,
    bounds: ui.Rect,
    left: usize,
    top: usize,
    width: usize,
    glyph: []const u8,
    aria_label: []const u8,
    fg: ui.Color,
    background: ?ui.Color,
    hover_background: ?ui.Color,
    ctx: *ButtonContext,
    sink: Sink,
    item: ?*Item,
    action: Action,
    enabled: bool,
) !*ui.Node {
    const node = try doc.createElement(.button);
    try node.setAttribute("type", "button");
    try node.setAttribute("role", "button");
    try node.setAttribute("aria-label", aria_label);
    try node.addClass(actions_css.Class.action_item);
    try node.addClass(actions_css.Class.action_label);
    try node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .background = background,
        .color = fg,
        .text_align = .center,
        .pointer = if (enabled) .pointer else .default,
        .dim = !enabled,
        .user_select = .none,
        .overflow = .hidden,
    });
    if (hover_background) |hover| if (enabled) try node.setHoverStyle(.{ .background = hover });
    if (!enabled) try node.addClass(list_css.Class.disabled);
    try node.setAttribute("aria-disabled", if (enabled) "false" else "true");
    node.setFocusable(enabled);
    if (enabled) try node.setTabIndex(0);
    _ = try node.appendChild(try doc.createText(glyph));
    ctx.node = node;
    try node.addEventListener(.{ .context = ctx, .click = ButtonContext.click, .key_down = ButtonContext.key });
    _ = try parent.appendChild(node);
    if (bounds.floatW() > 0) try sink.add_hit(sink.context, item, action, rect(bounds.x.snap() + left, bounds.y.snap() + top, width, 1));
    return node;
}

pub fn renderHeader(
    doc: *ui.Document,
    row: *ui.Node,
    model: *const Model,
    bounds: ui.Rect,
    theme: ?*const ThemeColors,
    host: ?Host,
    sink: Sink,
    position: notifications.NotificationsPosition,
) !void {
    try row.addClass(center_css.Class.notifications_center_header);
    const width = bounds.w.snap();
    if (width == 0) return;
    const fg = color(theme, "notificationCenterHeader.foreground", .{ 204, 204, 204 });
    const title_text = if (model.notifications.items.len == 0) "No new notifications" else "Notifications";
    const arena = doc.arena.allocator();
    const hide_icon = if (position == .top_right)
        notifications_actions.hideUpIcon
    else
        notifications_actions.hideIcon;
    const entries = [_]PlacedAction{
        .{ .action = .clear_all, .glyph = iconText(theme, notifications_actions.clearAllIcon), .aria_label = notifications_actions.clearAllLabel, .kind = .header_clear_all },
        .{ .action = .filter, .glyph = iconText(theme, notifications_actions.doNotDisturbIcon), .aria_label = notifications_actions.configureDoNotDisturbLabel, .kind = .header_dnd },
        .{ .action = .position, .glyph = iconText(theme, notifications_actions.positionIcon), .aria_label = notifications_actions.configurePositionLabel, .kind = .header_position },
        .{ .action = .hide, .glyph = iconText(theme, hide_icon), .aria_label = notifications_actions.hideLabel, .kind = .header_hide },
    };
    var positions: [entries.len]?usize = @splat(null);
    var right = width -| right_padding;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const cells = doc.measureText(entries[i].glyph);
        if (right < cells) break;
        right -= cells;
        positions[i] = right;
        if (i > 0) right -|= toolbar_gap;
    }
    const title = try doc.createElement(.span);
    try title.addClass(center_css.Class.notifications_center_header_title);
    try title.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .width = .{ .cells = @floatFromInt(@max(right -| 1, 1)) },
        .color = fg,
        .bold = true,
        .white_space = .pre,
        .overflow = .hidden,
    });
    _ = try title.appendChild(try doc.createText(title_text));
    _ = try row.appendChild(title);
    const toolbar = try doc.createElement(.div);
    try toolbar.addClass(center_css.Class.notifications_center_header_toolbar);
    try toolbar.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .cells = 1 } });
    _ = try row.appendChild(toolbar);

    const clearEnabled = if (model.notifications.items.len == 0) false else blk: {
        if (host) |h| if (h.clear_all_enabled) |check| break :blk check(h.context, model);
        for (model.notifications.items) |item| if (!item.hasActiveProgress()) break :blk true;
        break :blk false;
    };
    for (entries, positions) |entry, maybe_position| {
        const left = maybe_position orelse continue;
        const cells = doc.measureText(entry.glyph);
        const ctx = try arena.create(ButtonContext);
        ctx.* = .{
            .kind = entry.kind,
            .host = host,
            .model = model,
            .node = undefined,
            .action = null,
        };
        _ = try addStyledButton(
            doc,
            toolbar,
            bounds,
            left,
            0,
            cells,
            entry.glyph,
            entry.aria_label,
            fg,
            null,
            color(theme, "toolbar.hoverBackground", .{ 64, 64, 64 }),
            ctx,
            sink,
            null,
            entry.action,
            if (entry.action == .clear_all) clearEnabled else true,
        );
    }
}

pub fn renderItem(
    doc: *ui.Document,
    row: *ui.Node,
    item: *Item,
    bounds: ui.Rect,
    theme: ?*const ThemeColors,
    focused: bool,
    host: ?Host,
    sink: Sink,
    position: notifications.NotificationsPosition,
) !void {
    try row.addClass(list_css.Class.notification_list_item);
    if (item.expanded) try row.addClass(list_css.Class.expanded);
    const width = bounds.w.snap();
    const height = bounds.h.snap();
    if (width < 6 or height == 0) return;
    const fg = color(theme, "notifications.foreground", .{ 204, 204, 204 });
    _ = focused;
    const arena = doc.arena.allocator();
    try row.setAttribute("aria-label", try accessibilityLabel(arena, item));
    const available = computeMessageWidth(item, width);
    const message_rows = @min(textRows(item, width), height);

    // Upstream template order: the details row appears first for keyboard
    // access to notification buttons; the main row follows (the browser uses
    // flex-direction: column-reverse; the terminal positions both absolutely).
    const details_row = try doc.createElement(.div);
    try details_row.addClass(list_css.Class.notification_list_item_details_row);
    try details_row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(message_rows) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height -| message_rows) },
        .overflow = .hidden,
    });
    _ = try row.appendChild(details_row);

    const main_row = try doc.createElement(.div);
    try main_row.addClass(list_css.Class.notification_list_item_main_row);
    try main_row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(message_rows) },
    });
    _ = try row.appendChild(main_row);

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
    const icon = try doc.createElement(.div);
    try icon.addClass(list_css.Class.notification_list_item_icon);
    try icon.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 1 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 1 },
        .height = .{ .cells = 1 },
        .color = severity_color,
        .bold = true,
        .text_align = .center,
    });
    _ = try icon.appendChild(try doc.createText(severity_icon));
    _ = try main_row.appendChild(icon);

    if (available > 0) {
        _ = try renderMessage(
            doc,
            main_row,
            item,
            available,
            message_rows,
            theme,
            bounds,
            host,
            sink,
        );
    }

    // Toolbar actions are right aligned on the main row: configure (for
    // secondary actions), expand/collapse, then clear (unless progress is
    // active), matching NotificationTemplateRenderer.renderSecondaryActions.
    const message_overflows = item.canCollapse() and !item.expanded and textRows(item, width) > 1;
    var toolbar_actions: [3]PlacedAction = undefined;
    var toolbar_count: usize = 0;
    if (item.actions.secondary.len != 0) {
        toolbar_actions[toolbar_count] = .{ .action = .configure, .glyph = iconText(theme, notifications_actions.configureIcon), .aria_label = notifications_actions.configureLabel, .kind = .configure };
        toolbar_count += 1;
    }
    if (item.canCollapse() and (item.expanded or item.source != null or message_overflows)) {
        const expanded_icon = if (item.expanded)
            notifications_actions.getNotificationCollapseIcon(position)
        else
            notifications_actions.getNotificationExpandIcon(position);
        toolbar_actions[toolbar_count] = .{
            .action = .toggle,
            .glyph = iconText(theme, expanded_icon),
            .aria_label = if (item.expanded) notifications_actions.collapseLabel else notifications_actions.expandLabel,
            .kind = .toggle,
        };
        toolbar_count += 1;
    }
    if (!item.hasActiveProgress()) {
        toolbar_actions[toolbar_count] = .{
            .action = .close,
            .glyph = iconText(theme, notifications_actions.clearIcon),
            .aria_label = notifications_actions.clearLabel,
            .kind = .close,
        };
        toolbar_count += 1;
    }
    var toolbar_positions: [3]?usize = @splat(null);
    var right = width -| right_padding;
    var ti = toolbar_count;
    while (ti > 0) {
        ti -= 1;
        const cells = doc.measureText(toolbar_actions[ti].glyph);
        if (right < cells) break;
        right -= cells;
        toolbar_positions[ti] = right;
        if (ti > 0) right -|= toolbar_gap;
    }
    const toolbar_row = try doc.createElement(.div);
    try toolbar_row.addClass(list_css.Class.notification_list_item_toolbar_container);
    try toolbar_row.setStyle(.{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = @floatFromInt(width) }, .height = .{ .cells = 1 } });
    _ = try main_row.appendChild(toolbar_row);
    const toolbar_bounds = rect(bounds.x.snap(), bounds.y.snap(), width, 1);
    for (toolbar_actions[0..toolbar_count], toolbar_positions[0..toolbar_count]) |action, maybe_position| {
        const left = maybe_position orelse continue;
        const cells = doc.measureText(action.glyph);
        const ctx = try arena.create(ButtonContext);
        ctx.* = .{ .kind = action.kind, .item = item, .host = host, .node = undefined };
        _ = try addStyledButton(
            doc,
            toolbar_row,
            toolbar_bounds,
            left,
            0,
            cells,
            action.glyph,
            action.aria_label,
            fg,
            null,
            color(theme, "toolbar.hoverBackground", .{ 64, 64, 64 }),
            ctx,
            sink,
            item,
            action.action,
            true,
        );
    }

    var next_row = message_rows;
    if (item.expanded) if (item.source) |source| {
        if (next_row < height) {
            const source_node = try doc.createElement(.div);
            try source_node.addClass(list_css.Class.notification_list_item_source);
            try source_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = message_x },
                .top = .{ .cells = @floatFromInt(next_row - message_rows) },
                .width = .{ .cells = @floatFromInt(width -| message_x) },
                .height = .{ .cells = 1 },
                .color = fg,
                .white_space = .pre,
                .overflow = .hidden,
                .text_overflow = .ellipsis,
            });
            const label = try std.fmt.allocPrint(arena, "Source: {s}", .{source});
            _ = try source_node.appendChild(try doc.createText(label));
            _ = try details_row.appendChild(source_node);
            next_row += 1;
        }
    };

    if (item.hasActiveProgress() and next_row < height) {
        const state = item.progress_value.?.state;
        var buffer: [48]u8 = undefined;
        const progress_text = if (state.total) |total|
            std.fmt.bufPrint(&buffer, "{d}/{d}", .{ state.worked orelse 0, total }) catch "Working..."
        else
            "Working...";
        const progress = try doc.createElement(.div);
        try progress.addClass(list_css.Class.monaco_progress_container);
        try progress.addClass(list_css.Class.active);
        if (state.infinite) try progress.addClass(list_css.Class.infinite) else try progress.addClass(list_css.Class.discrete);
        try progress.setAttribute("role", "progressbar");
        if (state.worked) |worked| {
            const value = try std.fmt.allocPrint(arena, "{d}", .{worked});
            try progress.setAttribute("aria-valuenow", value);
        }
        try progress.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(next_row) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        });
        const bit = try doc.createElement(.div);
        try bit.addClass(list_css.Class.progress_bit);
        try bit.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = message_x },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width -| message_x) },
            .height = .{ .cells = 1 },
            .color = fg,
            .white_space = .pre,
        });
        _ = try bit.appendChild(try doc.createText(progress_text));
        _ = try progress.appendChild(bit);
        _ = try row.appendChild(progress);
        next_row += 1;
    }

    if (item.expanded and item.actions.primary.len != 0) {
        const buttons_container = try doc.createElement(.div);
        try buttons_container.addClass(list_css.Class.notification_list_item_buttons_container);
        try buttons_container.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(next_row - message_rows) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        });
        _ = try details_row.appendChild(buttons_container);
        var action_x: usize = message_x;
        for (item.actions.primary, 0..) |action, index| {
            const label = action.label();
            const cells = buttonLabelWidth(doc, label);
            if (action_x + cells > width) break;
            const secondary = index > 0;
            const button_fg = color(theme, if (secondary) "button.secondaryForeground" else "button.foreground", .{ 255, 255, 255 });
            const button_bg = color(theme, if (secondary) "button.secondaryBackground" else "button.background", .{ 14, 99, 156 });
            const hover_bg = color(theme, if (secondary) "button.secondaryHoverBackground" else "button.hoverBackground", .{ 17, 119, 187 });
            const enabled = action.enabled();
            const button = try doc.createElement(.button);
            try button.setAttribute("type", "button");
            try button.setAttribute("role", "button");
            try button.setAttribute("aria-label", label);
            try button.setAttribute("aria-disabled", if (enabled) "false" else "true");
            try button.addClass(list_css.Class.monaco_button);
            try button.addClass(list_css.Class.monaco_text_button);
            if (secondary) try button.addClass(list_css.Class.secondary);
            if (!enabled) try button.addClass(list_css.Class.disabled);
            try button.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(action_x) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(cells) },
                .height = .{ .cells = 1 },
                .background = button_bg,
                .color = button_fg,
                .text_align = .center,
                .pointer = if (enabled) .pointer else .default,
                .dim = !enabled,
                .user_select = .none,
                .overflow = .hidden,
                .white_space = .pre,
                .padding = .{ .left = 1, .right = 1 },
            });
            if (enabled) try button.setHoverStyle(.{ .background = hover_bg });
            _ = try button.appendChild(try doc.createText(label));
            button.setFocusable(true);
            try button.setTabIndex(0);
            const ctx = try arena.create(ButtonContext);
            ctx.* = .{
                .kind = .{ .primary = index },
                .item = item,
                .host = host,
                .node = button,
                .action = action,
            };
            try button.addEventListener(.{ .context = ctx, .click = ButtonContext.click, .key_down = ButtonContext.key });
            if (action.kind == .action) {
                const raw_action: *BaseAction = @ptrCast(@alignCast(action.context));
                const state = try arena.create(PrimaryActionState);
                state.* = .{ .node = button };
                const subscription = raw_action.on_did_change.listenDisposable(state, PrimaryActionState.changed) catch null;
                if (subscription) |sub| sink.add_subscription(sink.context, sub);
            }
            _ = try buttons_container.appendChild(button);
            try sink.add_hit(sink.context, item, .{ .primary = index }, rect(bounds.x.snap() + action_x, bounds.y.snap() + next_row, cells, 1));
            action_x += cells + 1;
        }
    }
}

pub fn messageAnchorForIndex(root: *ui.Node, index: usize) ?*ui.Node {
    var seen: usize = 0;
    var stack: [64]*ui.Node = undefined;
    var len: usize = 0;
    stack[0] = root;
    len = 1;
    while (len > 0) {
        len -= 1;
        const node = stack[len];
        if (node.isElement() and node.tag() == .a and node.getAttribute("href") != null) {
            if (seen == index) return node;
            seen += 1;
        }
        var child = node.lastChild();
        while (child) |value| : (child = value.previousSibling()) {
            if (len >= stack.len) break;
            stack[len] = value;
            len += 1;
        }
    }
    return null;
}
