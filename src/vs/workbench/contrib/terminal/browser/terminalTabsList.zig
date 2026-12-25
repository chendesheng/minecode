// Port of terminalTabsList.ts row layout and SplitView width thresholds.
//
// Terminal adaptation: one cell row still represents one list entry, and
// codicons remain single-cell glyphs, but the rows are built as retained DOM
// nodes (group marker, terminal icon, title, description and the split/kill
// action spans) instead of direct cell painting. The tab strip's root node
// owns the panel background for rows that are not visible. Layout, scrolling,
// selection and hit testing stay with `TerminalTabList`/`TerminalTabbedView`;
// the DOM only renders the state they already computed.

const std = @import("std");
const ui = @import("ui");
const TerminalService = @import("./terminalService.zig").TerminalService;
const TerminalInstance = @import("./terminalInstance.zig").TerminalInstance;
const terminal_strings = @import("../common/terminalStrings.zig");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");

pub const narrow_view_width = 5;
pub const wide_view_minimum_width = 10;
pub const default_width = 16;
pub const midpoint_view_width = (narrow_view_width + wide_view_minimum_width) / 2;
pub const action_bar_minimum_width = 14;
pub const maximum_width = 62;
pub const terminal_icon = "❯";
pub const split_icon = "⊞";
pub const kill_icon = "×";

fn resolveIcon(palette: ?*const ThemeColors, value: icon_presentation.Icon) []const u8 {
    return if (palette) |colors| colors.icon(value) else value.fallback;
}

pub fn runningIcon(palette: ?*const ThemeColors) []const u8 {
    return resolveIcon(palette, icon_presentation.codicon(codicons.Codicon.terminal, terminal_icon));
}

pub fn stoppedIcon(palette: ?*const ThemeColors) []const u8 {
    return resolveIcon(palette, icon_presentation.codicon(codicons.Codicon.warning, "!"));
}

pub fn splitIcon(palette: ?*const ThemeColors) []const u8 {
    return resolveIcon(palette, icon_presentation.codicon(codicons.Codicon.splitHorizontal, split_icon));
}

pub fn killIcon(palette: ?*const ThemeColors) []const u8 {
    return resolveIcon(palette, icon_presentation.codicon(codicons.Codicon.trash, kill_icon));
}

pub fn dragTargetIcon(palette: ?*const ThemeColors) []const u8 {
    return resolveIcon(palette, icon_presentation.codicon(codicons.Codicon.triangleRight, "▸"));
}

pub fn addIcon(palette: ?*const ThemeColors) []const u8 {
    return resolveIcon(palette, icon_presentation.codicon(codicons.Codicon.add, "+"));
}

pub fn dropdownIcon(palette: ?*const ThemeColors) []const u8 {
    return resolveIcon(palette, icon_presentation.codicon(codicons.Codicon.chevronDown, "⌄"));
}

pub const TerminalTabList = struct {
    width: usize = default_width,
    first_visible: usize = 0,
    hovered: ?usize = null,
    focused: bool = false,
    dragging_sash: bool = false,
    last_clicked: ?usize = null,
    last_click_ms: i64 = 0,
    last_sash_click_ms: ?i64 = null,
    dragging_pane_sash: ?usize = null,
    dragged_instance: ?usize = null,
    drag_start_y: usize = 0,
    drag_target: ?usize = null,
    /// Selection and focus are independent from the active terminal: moving
    /// focus (and selectionNavigation) must not activate a terminal.
    selection_index: ?usize = null,
    focus_index: ?usize = null,
    selection_buffer: [1]usize = .{0},
    /// Last active terminal index observed by the selection bridge.
    last_active_index: ?usize = null,

    pub fn scroll(self: *TerminalTabList, amount: isize, count: usize, height: usize) void {
        const next = @as(isize, @intCast(self.first_visible)) + amount;
        self.first_visible = @min(@as(usize, @intCast(@max(next, 0))), count -| height);
    }

    pub fn reveal(self: *TerminalTabList, index: usize, count: usize, height: usize) void {
        if (height == 0) return;
        if (index < self.first_visible) self.first_visible = index;
        if (index >= self.first_visible + height) self.first_visible = index + 1 - height;
        self.scroll(0, count, height);
    }

    pub fn resize(self: *TerminalTabList, width: usize) void {
        self.width = if (width < midpoint_view_width)
            narrow_view_width
        else
            std.math.clamp(width, wide_view_minimum_width, maximum_width);
    }

    pub fn idealWidth(service: *const TerminalService) usize {
        var width: usize = wide_view_minimum_width;
        for (0..service.count()) |index| {
            const instance = service.at(index).?;
            const group = service.group.groupRange(index);
            const group_marker_width: usize = if (group.end - group.first > 1) 2 else 0;
            width = @max(width, textWidth(instance.displayTitle()) + textWidth(instance.labels.description) + 6 + group_marker_width);
        }
        return @min(width, maximum_width);
    }

    pub fn hasActionBar(width: usize) bool {
        return width >= action_bar_minimum_width;
    }
};

/// Port of `TerminalTabsAccessibilityProvider` from `terminalTabsList.ts`.
pub const TerminalTabsAccessibilityProvider = struct {
    service: *const TerminalService,

    pub fn getWidgetAriaLabel(_: *const TerminalTabsAccessibilityProvider) []const u8 {
        return "Terminal tabs";
    }

    pub fn getAriaLabel(self: *const TerminalTabsAccessibilityProvider, instance: *const TerminalInstance, allocator: std.mem.Allocator) ![]u8 {
        const title = try terminal_strings.getTerminalAccessibleTitle(allocator, instance.displayTitle(), instance.host_label);
        defer allocator.free(title);
        const items = self.service.group.instances.items;
        var index: ?usize = null;
        for (items, 0..) |candidate, i| {
            if (candidate == instance) {
                index = i;
                break;
            }
        }
        if (index) |i| {
            const range = self.service.group.groupRange(i);
            if (range.end - range.first > 1) {
                return std.fmt.allocPrint(allocator, "Terminal {d} {s}, split {d} of {d}", .{
                    instance.id,
                    title,
                    i - range.first + 1,
                    range.end - range.first,
                });
            }
        }
        return std.fmt.allocPrint(allocator, "Terminal {d} {s}", .{ instance.id, title });
    }
};

/// The state one painted tab row needs. `TerminalTabList.renderDom` derives it
/// from the terminal service; tests build it directly so row painting can be
/// asserted without a process-backed service.
pub const TabRow = struct {
    index: usize = 0,
    title: []const u8,
    description: []const u8 = "",
    running: bool = true,
    active: bool = false,
    focused: bool = false,
    hovered: bool = false,
    drag_target: bool = false,
    group_first: bool = false,
    group_last: bool = false,
    in_group: bool = false,
};

/// Builds the tab strip under `parent` in surface-local coordinates. The
/// caller owns the surface and rebuilds the tree when its signature changes;
/// this function does not retain anything.
pub fn renderDom(
    doc: *ui.Document,
    parent: *ui.Node,
    service: *const TerminalService,
    list: *const TerminalTabList,
    left: usize,
    top: usize,
    width: usize,
    height: usize,
    palette: ?*const ThemeColors,
) !void {
    const strip = try doc.createElement(.div);
    try strip.setAttribute("role", "listbox");
    try strip.setAttribute("data-terminal", "empty_tabs");
    try strip.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .background = color(palette, "panel.background", .{ 30, 30, 33 }),
        .overflow = .hidden,
    });
    _ = try parent.appendChild(strip);

    const first = @min(list.first_visible, service.count() -| height);
    const end = @min(first + height, service.count());
    const selected: ?usize = list.selection_index orelse if (list.last_active_index == null) service.group.active else null;
    const focused = list.focus_index orelse selected;
    var index = first;
    while (index < end) : (index += 1) {
        const instance = service.at(index).?;
        const group = service.group.groupRange(index);
        const in_group = group.end - group.first > 1;
        try appendRow(doc, strip, 0, index - first, width, .{
            .index = index,
            .title = instance.displayTitle(),
            .description = instance.labels.description,
            .running = instance.isRunning(),
            .active = (selected != null and selected.? == index) or instance.tab_selected,
            .focused = list.focused and focused != null and focused.? == index,
            .hovered = list.hovered == index,
            .drag_target = list.drag_target == index and list.dragged_instance != instance.id,
            .group_first = in_group and index == group.first,
            .group_last = in_group and index + 1 == group.end,
            .in_group = in_group,
        }, palette);
    }
}

/// Renders the visible tab window into a ScrollView content node. Rows use
/// content coordinates (their absolute tab index) so the ScrollView's
/// translated content shows `first_visible` at the top.
pub fn renderRows(
    doc: *ui.Document,
    content: *ui.Node,
    service: *const TerminalService,
    list: *const TerminalTabList,
    width: usize,
    height: usize,
    palette: ?*const ThemeColors,
) !void {
    const first = @min(list.first_visible, service.count() -| height);
    const end = @min(first + height, service.count());
    const selected: ?usize = list.selection_index orelse if (list.last_active_index == null) service.group.active else null;
    const focused = list.focus_index orelse selected;
    var index = first;
    while (index < end) : (index += 1) {
        const instance = service.at(index).?;
        const group = service.group.groupRange(index);
        const in_group = group.end - group.first > 1;
        try appendRow(doc, content, 0, index, width, .{
            .index = index,
            .title = instance.displayTitle(),
            .description = instance.labels.description,
            .running = instance.isRunning(),
            .active = (selected != null and selected.? == index) or instance.tab_selected,
            .focused = list.focused and focused != null and focused.? == index,
            .hovered = list.hovered == index,
            .drag_target = list.drag_target == index and list.dragged_instance != instance.id,
            .group_first = in_group and index == group.first,
            .group_last = in_group and index + 1 == group.end,
            .in_group = in_group,
        }, palette);
    }
}

/// Appends one tab row at (left, top). The row background covers the whole tab
/// strip width, matching the former full-row cell fill, so the action strip
/// shares the active/hover background.
pub fn appendRow(
    doc: *ui.Document,
    parent: *ui.Node,
    left: usize,
    top: usize,
    width: usize,
    row: TabRow,
    palette: ?*const ThemeColors,
) !void {
    const bg = if (row.active)
        color(palette, if (row.focused) "list.activeSelectionBackground" else "list.inactiveSelectionBackground", .{ 55, 55, 60 })
    else if (row.hovered)
        color(palette, "list.hoverBackground", .{ 41, 45, 46 })
    else
        color(palette, "panel.background", .{ 30, 30, 33 });
    const fg = color(palette, if (row.active) "list.activeSelectionForeground" else "foreground", .{ 204, 204, 204 });
    const description_fg = color(palette, "descriptionForeground", .{ 150, 150, 150 });

    const node = try doc.createElement(.div);
    var buf: [32]u8 = undefined;
    try node.setAttribute("role", "option");
    try node.setAttribute("aria-selected", if (row.active) "true" else "false");
    try node.setAttribute("data-index", try std.fmt.bufPrint(&buf, "{d}", .{row.index}));
    try node.setAttribute("data-terminal", "tab");
    try node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .display = .flex,
        .align_items = .center,
        .white_space = .pre,
        .background = bg,
        .color = fg,
        .overflow = .hidden,
        .pointer = .pointer,
    });
    _ = try parent.appendChild(node);

    const actions = TerminalTabList.hasActionBar(width) and (row.hovered or (row.active and row.focused));

    const lead = try doc.createElement(.span);
    try lead.setStyle(.{
        .width = .{ .cells = 1 },
        .flex_shrink = 0,
        .white_space = .pre,
        .overflow = .hidden,
        .color = fg,
    });
    if (row.drag_target) _ = try lead.appendChild(try doc.createText(dragTargetIcon(palette)));
    _ = try node.appendChild(lead);

    const content = try doc.createElement(.div);
    try content.setStyle(.{
        .flex_grow = 1,
        .min_width = .{ .cells = 0 },
        .height = .{ .cells = 1 },
        .display = .flex,
        .align_items = .center,
        .overflow = .hidden,
        .white_space = .pre,
    });
    _ = try node.appendChild(content);

    if (row.in_group) {
        const prefix = if (row.group_first) "┌ " else if (row.group_last) "└ " else "├ ";
        const prefix_span = try doc.createElement(.span);
        try prefix_span.setStyle(.{ .flex_shrink = 0, .white_space = .pre, .color = fg });
        _ = try prefix_span.appendChild(try doc.createText(prefix));
        _ = try content.appendChild(prefix_span);
    }
    const status_span = try doc.createElement(.span);
    try status_span.setStyle(.{ .flex_shrink = 0, .white_space = .pre, .color = fg });
    _ = try status_span.appendChild(try doc.createText(if (row.running) runningIcon(palette) else stoppedIcon(palette)));
    _ = try content.appendChild(status_span);

    if (width >= midpoint_view_width) {
        const title_span = try doc.createElement(.span);
        try title_span.setStyle(.{
            .padding = .{ .left = 1 },
            .flex_shrink = 1,
            .min_width = .{ .cells = 0 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = fg,
        });
        _ = try title_span.appendChild(try doc.createText(row.title));
        _ = try content.appendChild(title_span);
        if (row.description.len > 0) {
            const desc_span = try doc.createElement(.span);
            try desc_span.setStyle(.{
                .padding = .{ .left = 1 },
                .flex_shrink = 1,
                .min_width = .{ .cells = 0 },
                .white_space = .pre,
                .overflow = .hidden,
                .color = description_fg,
            });
            _ = try desc_span.appendChild(try doc.createText(row.description));
            _ = try content.appendChild(desc_span);
        }
    }
    if (actions) {
        const bar = try doc.createElement(.div);
        try bar.setStyle(.{
            .flex_shrink = 0,
            .height = .{ .cells = 1 },
            .display = .flex,
            .align_items = .center,
            .gap = .{ .column = 1 },
            .padding = .{ .right = 1 },
        });
        const split_btn = try doc.createElement(.span);
        try split_btn.setAttribute("data-terminal", "split");
        try split_btn.setAttribute("role", "button");
        try split_btn.setStyle(.{ .width = .{ .cells = 1 }, .white_space = .pre, .color = fg, .pointer = .pointer });
        _ = try split_btn.appendChild(try doc.createText(splitIcon(palette)));
        _ = try bar.appendChild(split_btn);

        const kill_btn = try doc.createElement(.span);
        try kill_btn.setAttribute("data-terminal", "kill");
        try kill_btn.setAttribute("role", "button");
        try kill_btn.setStyle(.{ .width = .{ .cells = 1 }, .white_space = .pre, .color = fg, .pointer = .pointer });
        _ = try kill_btn.appendChild(try doc.createText(killIcon(palette)));
        _ = try bar.appendChild(kill_btn);

        _ = try node.appendChild(bar);
    }
}

pub fn color(palette: ?*const ThemeColors, key: []const u8, fallback: [3]u8) ui.Color {
    return if (palette) |colors| colors.color(key, fallback) else ui.Color{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
}

fn textWidth(text: []const u8) usize {
    const view = std.unicode.Utf8View.init(text) catch return 0;
    var iterator = view.iterator();
    var width: usize = 0;
    while (iterator.nextCodepoint()) |glyph| width += ui.dom.defaultMeasureWidth(glyph);
    return width;
}

test "terminal tabs: rows render as DOM spans with hover, focus and action accents" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 20, .rows = 3 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 3 },
    });
    doc.setRoot(root);

    try appendRow(doc, root, 0, 0, 20, .{
        .title = "bash",
        .description = "~",
        .running = true,
        .active = true,
        .focused = true,
    }, null);
    try appendRow(doc, root, 0, 1, 20, .{ .title = "zsh", .hovered = true }, null);
    try appendRow(doc, root, 0, 2, 20, .{ .title = "dead", .running = false }, null);
    try surface.paintFrame();

    const active_row = try surface.grid().rowText(allocator, 0);
    defer allocator.free(active_row);
    try std.testing.expect(std.mem.indexOf(u8, active_row, terminal_icon) != null);
    try std.testing.expect(std.mem.indexOf(u8, active_row, "bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, active_row, "~") != null);
    try std.testing.expect(std.mem.indexOf(u8, active_row, split_icon) != null);
    try std.testing.expect(std.mem.indexOf(u8, active_row, kill_icon) != null);

    // The active and focused row uses the active-selection background; the
    // hovered row uses the hover background.
    const active_bg = ui.cell.packColor(ui.Color{ .r = 55, .g = 55, .b = 60 });
    const hover_bg = ui.cell.packColor(ui.Color{ .r = 41, .g = 45, .b = 46 });
    try std.testing.expectEqual(active_bg, surface.grid().bg[surface.grid().index(0, 0)]);
    try std.testing.expectEqual(hover_bg, surface.grid().bg[surface.grid().index(0, 1)]);

    const dead_row = try surface.grid().rowText(allocator, 2);
    defer allocator.free(dead_row);
    try std.testing.expect(std.mem.indexOf(u8, dead_row, "!") != null);

    // The row is a pointer target and its title/description are text nodes.
    const row_node = root.firstChild().?;
    try std.testing.expectEqual(ui.Pointer.pointer, row_node.computedStyle().pointer);
    const content = try row_node.textContentAlloc(allocator);
    defer allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "~") != null);
}
