// Port of the terminal subset of
// `src/vs/workbench/browser/parts/views/viewPane.ts`.
//
// Pane headers share the twisty, title, and toolbar layout. The container
// supplies expansion, focus and hover state as in Pane and PaneView.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const views = @import("../../../common/views.zig");
const theme_colors_mod = @import("../../themeColors.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");

pub const css = @import("./media/paneviewlet_css.zig");

const platform_actions = @import("../../../../platform/actions/common/actions.zig");
const views_service = @import("../../../services/views/common/viewsService.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

pub const ViewLookup = enum {
    active,
    // Compatibility for the terminal's existing commands which operate on
    // an eagerly constructed but hidden view. Upstream ViewAction uses active.
    registered,
};

/// Port of ViewAction.run and runInView. Zig factories bind the view type and
/// arguments that upstream represents using subclasses.
pub fn viewAction(comptime View: type, comptime lookup: ViewLookup, comptime command: platform_actions.ICommandAction, comptime f1: bool, comptime run: anytype, comptime args: anytype) platform_actions.Action2 {
    return .{
        .command = command,
        .f1 = f1,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn invoke(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
                const service = (try accessor.get(views_service.views_service_id)).*;
                const view = (if (lookup == .active) service.getActiveViewWithId(View) else service.getViewWithId(View)) orelse return;
                const result = @call(.auto, run, .{view} ++ args);
                if (@typeInfo(@TypeOf(result)) == .error_union) try result;
            }
        }.invoke,
    };
}

pub const ShowActions = views.ShowActions;

pub const Hit = union(enum) {
    toggle,
    action: []const u8,
};

pub const Header = struct {
    allocator: Allocator,
    title: []const u8,
    actions: []const views.TitleAction = &.{},
    collapsed: bool = false,
    focused_action: ?usize = null,
    outdated: bool = false,
    test_id: ?[]const u8 = null,
    body: @import("../../../../base/browser/ui/viewBody.zig").ViewBody = .{},
    nodes: std.ArrayList(NodeRef),
    signature: u64 = 0,

    pub const NodeRef = struct { id: []const u8, node: *ui.Node, toggle: bool = false };

    pub fn init(allocator: Allocator, title: []const u8) Header {
        return .{
            .allocator = allocator,
            .title = title,
            .nodes = .empty,
        };
    }

    pub fn deinit(self: *Header) void {
        self.body.deinit();
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn setActions(self: *Header, actions: []const views.TitleAction) void {
        self.actions = actions;
    }

    /// Moves the pointer over the header surface. The library resolves the
    /// element under the cell, keeps the hover chain and repaints the hover
    /// style on the next `paintFrame`; layout errors only lose the highlight.
    pub fn setHoveredAt(self: *Header, x: usize, y: usize) void {
        const root = self.body.element orelse return;
        _ = root.ownerDocument().defaultView().?.updateHoverAt(x, y) catch {};
    }

    pub fn clearHover(self: *Header) void {
        const root = self.body.element orelse return;
        var target = root.ownerDocument().hoverTarget();
        while (target) |node| : (target = node.parent) {
            if (node == root) {
                _ = root.ownerDocument().defaultView().?.clearHover();
                return;
            }
        }
    }

    pub fn render(
        self: *Header,
        parent: *ui.Node,
        rect: ui.Rect,
        palette: ?*const theme_colors_mod.ThemeColors,
        focused: bool,
    ) !void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;

        const colors = colorsFor(palette);
        var hasher = std.hash.Wyhash.init(0);
        hashText(&hasher, self.title);
        hasher.update(std.mem.asBytes(&x));
        hasher.update(std.mem.asBytes(&y));
        hasher.update(std.mem.asBytes(&width));
        hasher.update(std.mem.asBytes(&height));
        hasher.update(&[_]u8{
            @intFromBool(self.collapsed),
            @intFromBool(self.outdated),
            @intFromBool(focused),
        });
        const focused_action = self.focused_action orelse std.math.maxInt(usize);
        hasher.update(std.mem.asBytes(&focused_action));
        const palette_ptr: usize = if (palette) |value| @intFromPtr(value) else 0;
        hasher.update(std.mem.asBytes(&palette_ptr));
        for (self.actions) |action| {
            hashText(&hasher, action.id);
            hashText(&hasher, action.label);
            hasher.update(std.mem.asBytes(&@as(usize, action.label_max_width orelse 0)));
            if (action.icon) |icon| {
                hasher.update(if (palette) |icon_colors| icon_colors.icon(icon) else icon.fallback);
                hasher.update(&[_]u8{0});
            } else {
                hasher.update(std.mem.asBytes(&action.glyph));
            }
            hasher.update(&[_]u8{ @intFromBool(action.enabled), @intFromBool(action.show_label) });
        }
        const signature = hasher.final();

        if (self.body.element == null) _ = try parent.ownerDocument().registerSheet(css.sheet);
        try self.body.mount(parent);
        const holder = try self.body.layout(x, y, width, height, null);
        try holder.setTestId(self.test_id);
        const doc = parent.ownerDocument();
        if (!holder.isFocusableFlag()) {
            holder.setFocusable(true);
            try holder.setTabIndex(-1);
            try holder.setAttribute("role", "button");
        }

        if (self.signature != signature or holder.firstChild() == null) {
            try holder.setAttribute("aria-expanded", if (self.collapsed) "false" else "true");
            holder.clearChildren();
            self.nodes.clearRetainingCapacity();

            const root = try doc.createElement(.div);
            try root.addClass(css.Class.pane_header);
            const is_gui = doc.viewport.mode == .gui;
            const section_border = if (palette) |p| p.colorOr("sideBarSectionHeader.border", p.colorOr("sideBar.border", .{ .r = 50, .g = 50, .b = 54 })) else ui.Color{ .r = 50, .g = 50, .b = 54 };
            try root.setStyle(.{
                .height = .{ .cells = @floatFromInt(height) },
                .border = if (is_gui) .{ .top = 1 } else null,
                .border_style = if (is_gui) .single else null,
                .border_color = if (is_gui) section_border else null,
                .background = colors.background,
                .color = colors.foreground,
            });

            if (focused) try root.setDecoration(.{ .focus_ring = .{ .color = colors.focus_border, .fallback_background = colors.focus_background } });
            const twistie = try doc.createElement(.span);
            try twistie.addClass(css.Class.twisty);
            const twistie_icon = icon_presentation.disclosureIcon(!self.collapsed);
            const twistie_glyph = if (palette) |icon_colors| icon_colors.icon(twistie_icon) else twistie_icon.fallback;
            const twistie_svg = icon_presentation.codiconText(twistie_icon) orelse twistie_glyph;
            if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, twistie_svg)) {
                try twistie.setStyle(.{
                    .display = .inline_flex,
                    .align_items = .center,
                    .justify_content = .center,
                    .padding = .{ .left = 1 },
                    .flex_shrink = 0,
                });
                _ = try ui.Icon.appendSvg(twistie, twistie_svg, colors.foreground, 14);
            } else {
                _ = try twistie.appendText(twistie_glyph);
            }
            _ = try root.appendChild(twistie);
            try self.nodes.append(self.allocator, .{ .id = "", .node = twistie, .toggle = true });

            const label = try doc.createElement(.span);
            try label.addClass(css.Class.title);
            _ = try label.appendText(self.title);
            _ = try root.appendChild(label);
            try self.nodes.append(self.allocator, .{ .id = "", .node = label, .toggle = true });

            if (self.outdated) {
                const badge = try doc.createElement(.span);
                try badge.setStyle(.{
                    .padding = .{ .left = 1, .right = 1 },
                    .flex_shrink = 0,
                    .background = colors.badge_background,
                    .color = colors.badge_foreground,
                });
                _ = try badge.appendText("Outdated");
                _ = try root.appendChild(badge);
            }

            const toolbar = try doc.createElement(.div);
            try toolbar.addClass(css.Class.actions);
            _ = try root.appendChild(toolbar);
            for (self.actions, 0..) |action, action_index| {
                const action_focused = self.focused_action == action_index;
                const button = try titleActionButton(doc, .div, action, palette, null);
                if (action_focused) try button.setDecoration(.{ .focus_ring = .{ .color = colors.focus_border, .fallback_background = colors.focus_background } });
                try button.setHoverStyle(.{ .background = colors.hover_background });
                _ = try toolbar.appendChild(button);
                try self.nodes.append(self.allocator, .{ .id = action.id, .node = button });
            }
            _ = try holder.appendChild(root);
            self.signature = signature;
        }

        // Hover is live paint state, not part of the signature. The owning
        // window repaints the header through its already-mounted DOM.
    }

    pub fn hitTest(self: *const Header, rect: ui.Rect, x: usize, y: usize) ?Hit {
        const rect_x = rect.x.snap();
        const rect_y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0 or y < rect_y or y >= rect_y + height or x < rect_x or x >= rect_x + width) return null;
        const cell_x = @as(f64, @floatFromInt(x)) + 0.5;
        for (self.nodes.items) |entry| {
            const bounds = entry.node.boundingRect();
            if (cell_x < bounds.floatX() or cell_x >= bounds.floatRight()) continue;
            if (entry.toggle) return .toggle;
            return .{ .action = entry.id };
        }
        return .toggle;
    }
};

/// A view's title actions also appear in the sidebar title when the pane is merged.
pub fn titleActionButton(doc: *ui.Document, tag: ui.dom.Tag, action: views.TitleAction, palette: ?*const theme_colors_mod.ThemeColors, background: ?ui.Color) !*ui.Node {
    const button = try doc.createElement(tag);
    try button.addClass(css.Class.action_item);
    const named = action.show_label and action.label.len > 0;
    var glyph_buf: [4]u8 = undefined;
    const glyph = if (action.icon) |icon|
        (if (palette) |colors| colors.icon(icon) else icon.fallback)
    else
        glyph_buf[0..(std.unicode.utf8Encode(action.glyph, &glyph_buf) catch 0)];
    try button.setStyle(.{
        .background = background,
        .dim = !action.enabled,
        .flex_shrink = if (named) 1 else 0,
        .min_width = .{ .cells = @floatFromInt(doc.measureText(glyph) + @intFromBool(named)) },
    });
    const icon_node = try doc.createElement(.span);
    try icon_node.addClass(css.Class.action_icon);
    const svg_glyph = if (action.icon) |icon| icon_presentation.codiconText(icon) orelse glyph else glyph;
    const icon_fg = if (palette) |colors| colors.colorOr("icon.foreground", colors.text()) else ui.Color{ .r = 204, .g = 204, .b = 204 };
    if (doc.viewport.mode == .gui and ui.Icon.canRenderSvg(doc, svg_glyph)) {
        try icon_node.setStyle(.{
            .display = .inline_flex,
            .align_items = .center,
            .justify_content = .center,
            .flex_shrink = 0,
        });
        _ = try ui.Icon.appendSvg(icon_node, svg_glyph, icon_fg, 14);
    } else {
        _ = try icon_node.appendText(glyph);
    }
    _ = try button.appendChild(icon_node);
    if (named) {
        const name = try doc.createElement(.span);
        try name.addClass(css.Class.action_name);
        if (action.label_max_width) |max| try name.setStyle(.{ .max_width = .{ .cells = @floatFromInt(max) } });
        _ = try name.appendText(action.label);
        _ = try button.appendChild(name);
    }
    return button;
}

const Colors = struct {
    background: ui.Color,
    foreground: ui.Color,
    hover_background: ui.Color,
    focus_border: ui.Color,
    focus_background: ui.Color,
    badge_background: ui.Color,
    badge_foreground: ui.Color,
};

fn colorsFor(palette: ?*const theme_colors_mod.ThemeColors) Colors {
    if (palette) |colors| {
        const background = colors.color("sideBarSectionHeader.background", .{ 38, 38, 42 });
        const foreground = colors.colorOr("sideBarSectionHeader.foreground", colors.colorOr("sideBar.foreground", colors.text()));
        return .{
            .background = background,
            .foreground = foreground,
            .hover_background = colors.color("toolbar.hoverBackground", .{ 90, 93, 94 }),
            .focus_border = colors.color("focusBorder", .{ 0, 122, 204 }),
            .focus_background = colors.color("toolbar.hoverBackground", .{ 58, 61, 65 }),
            .badge_background = colors.color("badge.background", .{ 97, 97, 97 }),
            .badge_foreground = colors.color("badge.foreground", .{ 255, 255, 255 }),
        };
    }
    return .{
        .background = .{ .r = 38, .g = 38, .b = 42 },
        .foreground = .{ .r = 204, .g = 204, .b = 204 },
        .hover_background = .{ .r = 90, .g = 93, .b = 94 },
        .focus_border = .{ .r = 0, .g = 122, .b = 204 },
        .focus_background = .{ .r = 58, .g = 61, .b = 65 },
        .badge_background = .{ .r = 97, .g = 97, .b = 97 },
        .badge_foreground = .{ .r = 255, .g = 255, .b = 255 },
    };
}

fn hashText(hasher: *std.hash.Wyhash, text: []const u8) void {
    hasher.update(text);
    hasher.update(&[_]u8{0});
}

test "view pane header paints title/actions and hit-tests them" {
    const allocator = std.testing.allocator;
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 1 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var header = Header.init(allocator, "Explorer");
    defer header.deinit();
    const actions = [_]views.TitleAction{
        .{ .id = "settings", .label = "Settings", .glyph = 0x2699, .enabled = true, .show_label = true },
    };
    header.setActions(&actions);
    header.outdated = true;
    const rect = ui.Rect.fromFloats(0, 0, 40, 1);
    try header.render(parent, rect, null, false);
    try ui_window.paintFrame();

    const text = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Explorer") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Outdated") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\u{2699} Settings") != null);
    try std.testing.expect(header.hitTest(rect, 1, 0) != null);
    try std.testing.expect(header.hitTest(rect, 39, 0) != null);
    try std.testing.expect(header.hitTest(rect, 1, 1) == null);

    const title_col = std.mem.indexOfScalar(u32, ui_window.grid().cluster, 'E').?;
    const title_fg = ui_window.grid().fg[title_col];
    const title_bg = ui_window.grid().bg[title_col];
    try header.render(parent, rect, null, true);
    try ui_window.paintFrame();
    try std.testing.expectEqual(title_fg, ui_window.grid().fg[title_col]);
    try std.testing.expect(title_bg != ui_window.grid().bg[title_col]);
    try std.testing.expectEqual(@as(u16, 0), ui_window.grid().attrs[title_col] & ui.cell.Attr.underline);

    ui_window.setCellBorders(true);
    ui_window.border_capabilities = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect\x1b\\").?;
    try header.render(parent, rect, null, true);
    try ui_window.paintFrame();
    try std.testing.expectEqual(title_fg, ui_window.grid().fg[title_col]);
    try std.testing.expectEqual(title_bg, ui_window.grid().bg[title_col]);
    try std.testing.expect(ui_window.grid().border[title_col] != 0);
}

test "narrow toolbar keeps action padding and ellipsizes the pane title" {
    const a = std.testing.allocator;
    var ui_window = try ui.Window.init(a, .{ .cols = 48, .rows = 1 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var header = Header.init(a, "Source Control Graph");
    defer header.deinit();
    header.setActions(&.{
        .{ .id = "filter", .label = "Auto", .glyph = 'B', .show_label = true },
        .{ .id = "pull", .label = "Pull", .glyph = 'v' },
        .{ .id = "push", .label = "Push", .glyph = '^' },
    });
    for ([_]usize{ 48, 25, 19, 48 }) |width| {
        const rect: ui.Rect = ui.Rect.fromFloats(0, 0, @floatFromInt(width), 1);
        try header.render(parent, rect, null, false);
        try ui_window.paintFrame();
        const text = try ui_window.grid().rowText(a, 0);
        defer a.free(text);
        if (width == 25) try std.testing.expect(std.mem.indexOf(u8, text, "…") != null);
        if (width >= 25) try std.testing.expect(std.mem.indexOf(u8, text, "B Auto") != null);
        for ([_][]const u8{ "pull", "push" }, 0..) |id, index| {
            const start = width - 7 + index * 3;
            try std.testing.expectEqual(@as(u32, if (index == 0) 'v' else '^'), ui_window.grid().cluster[start + 1]);
            for (start..start + 3) |col| try std.testing.expectEqualStrings(id, header.hitTest(rect, col, 0).?.action);
        }
    }
}
