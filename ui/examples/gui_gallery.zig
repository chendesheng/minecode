//! Native macOS GUI gallery hosting all UI examples from the TUI gallery.
//!
//! Displays a `ui.ScrollView`-backed macOS dark-mode navigation sidebar on the
//! left and the active example scene on the right inside a single AppKit +
//! Metal + CoreText window. Click any sidebar item (or scroll/drag the sidebar
//! scrollbar) to switch scenes; `Cmd+[` / `Cmd+]` and `Alt+Up` / `Alt+Down`
//! switch scenes even when the active scene owns keyboard focus; `Up`/`Down`/
//! `PageUp`/`PageDown`/`Home`/`End` navigate when the scene does not capture
//! keys. `Cmd+Q` quits.
//!
//! Run with `zig build gui-examples` or `cd ui && zig build gui-examples`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const hello = @import("hello.zig");
const list = @import("list.zig");
const icons = @import("icons.zig");
const layout = @import("layout.zig");
const flex = @import("flex.zig");
const flex_toolbar = @import("flex_toolbar.zig");
const flex_cards = @import("flex_cards.zig");
const flex_columns = @import("flex_columns.zig");
const flex_reverse = @import("flex_reverse.zig");
const width_bounds = @import("width_bounds.zig");
const flex_bounds = @import("flex_bounds.zig");
const overflow = @import("overflow.zig");
const wrap = @import("wrap.zig");
const borders = @import("borders.zig");
const table = @import("table.zig");
const markdown = @import("markdown.zig");
const image = @import("image.zig");
const tree = @import("tree.zig");
const styling = @import("styling.zig");
const css = @import("css.zig");
const focus = @import("focus.zig");
const mouse = @import("mouse.zig");
const mouse_events = @import("mouse_events.zig");
const todo = @import("todo.zig");
const inputbox = @import("inputbox.zig");
const context_menu = @import("context_menu.zig");
const select = @import("select.zig");
const spinner = @import("spinner.zig");

const Allocator = std.mem.Allocator;
const HostType = ui.GuiHost(ui.platform.Native);

const Tab = struct {
    label: []const u8,
    open: *const fn (Allocator) anyerror!common.Example,
};

const layout_tabs = [_]Tab{
    .{ .label = "Absolute & Align", .open = layout.layoutExample },
    .{ .label = "Flex", .open = flex.flexExample },
    .{ .label = "Toolbar", .open = flex_toolbar.flexToolbarExample },
    .{ .label = "Cards", .open = flex_cards.flexCardsExample },
    .{ .label = "Columns", .open = flex_columns.flexColumnsExample },
    .{ .label = "Reverse", .open = flex_reverse.flexReverseExample },
    .{ .label = "Flex Bounds", .open = flex_bounds.flexBoundsExample },
};

const mouse_tabs = [_]Tab{
    .{ .label = "List & Drag", .open = mouse.mouseExample },
    .{ .label = "Events & Hover", .open = mouse_events.mouseEventsExample },
};

const max_tabs = layout_tabs.len;

const Entry = struct {
    title: []const u8,
    heading: []const u8,
    subtitle: []const u8,
    open: *const fn (Allocator) anyerror!common.Example,
    tabs: []const Tab = &.{},
    font_family: ui.FontFamilyId = .monospace,
    font_size_px: f32 = 14.0,
    full_bleed: bool = false,
};

const entries = [_]Entry{
    .{ .title = "hello", .heading = "Hello", .subtitle = "Basic styled box and text rendering", .open = hello.helloExample },
    .{ .title = "list", .heading = "List", .subtitle = "Unordered, ordered, nested, and task lists", .open = list.listExample },
    .{ .title = "icons", .heading = "Icons", .subtitle = "Self-sizing Codicon and Nerd Font icons", .open = icons.iconsExample },
    .{ .title = "layout", .heading = "Layout & Flex", .subtitle = "Block flow, absolute positioning, and flexbox layouts", .open = layout.layoutExample, .tabs = &layout_tabs },
    .{ .title = "width bounds", .heading = "Width Bounds", .subtitle = "Min-width and max-width constraints in block flow", .open = width_bounds.widthBoundsExample },
    .{ .title = "overflow", .heading = "Overflow", .subtitle = "Clipping, hidden overflow, and ellipsis", .open = overflow.overflowExample },
    .{ .title = "wrap", .heading = "Text Wrap", .subtitle = "UAX #14 line breaking, nowrap, preformatted text, and alignment", .open = wrap.wrapExample },
    .{ .title = "borders", .heading = "Borders, Radius & Shadows", .subtitle = "CSS border widths, styles, corner radii, and box shadows", .open = borders.bordersExample, .font_family = .system_ui, .full_bleed = true },
    .{ .title = "table", .heading = "Table", .subtitle = "HTML table columns, spanning, and borders", .open = table.tableExample },
    .{ .title = "markdown", .heading = "Markdown", .subtitle = "Proportional typography, inline SVGs, code blocks, and disclosures", .open = markdown.markdownExample, .font_family = .system_ui, .full_bleed = true },
    .{ .title = "image", .heading = "Image", .subtitle = "Replaced img elements, async loading, and animated GIF playback", .open = image.imageExample },
    .{ .title = "tree", .heading = "Tree", .subtitle = "Collapsible tree view with keyboard navigation", .open = tree.treeExample },
    .{ .title = "styling", .heading = "Styling", .subtitle = "Colors, weights, underlines, and text decorations", .open = styling.stylingExample },
    .{ .title = "css", .heading = "CSS", .subtitle = "Array-backed class stylesheets and style inheritance", .open = css.cssExample },
    .{ .title = "focus", .heading = "Focus", .subtitle = "Tab focus traversal, focus/blur, and focusin/focusout", .open = focus.focusExample },
    .{ .title = "mouse", .heading = "Mouse", .subtitle = "Hit testing, hover states, drag selection, and live DOM event log", .open = mouse.mouseExample, .tabs = &mouse_tabs },
    .{ .title = "todo", .heading = "Todo", .subtitle = "Interactive TodoMVC built on UI DOM widgets", .open = todo.todoGalleryExample, .font_family = .system_ui, .full_bleed = true },
    .{ .title = "inputbox", .heading = "Input Box", .subtitle = "Single-line text inputs with IME, selection, and focus rings", .open = inputbox.inputboxExample, .font_family = .system_ui, .full_bleed = true },
    .{ .title = "context menu", .heading = "Context Menu", .subtitle = "Native-styled popup menus, submenus, and shortcuts", .open = context_menu.contextMenuExample, .font_family = .system_ui, .full_bleed = true },
    .{ .title = "select", .heading = "Select", .subtitle = "Dropdown select controls with keyboard and pointer navigation", .open = select.selectExample, .font_family = .system_ui, .full_bleed = true },
    .{ .title = "spinner", .heading = "Spinner", .subtitle = "Animated activity indicator variants", .open = spinner.spinnerExample },
};

const sidebar_width_px: f32 = 212.0;
const header_height_px: f32 = 40.0;
const footer_height_px: f32 = 30.0;
const page_header_height_px: f32 = 88.0;
const tab_bar_height_px: f32 = 42.0;
const stage_pad_x_px: f32 = 16.0;
const stage_pad_y_px: f32 = 12.0;
const item_height_px: f32 = 28.0;
const item_gap_px: f32 = 0.0;
const item_step_px: f32 = item_height_px + item_gap_px;
const list_pad_top_px: f32 = 6.0;
const list_pad_bottom_px: f32 = 8.0;
const item_margin_x_px: f32 = 8.0;
const item_pad_x_px: f32 = 10.0;

const sidebar_bg = common.rgb(24, 24, 29);
const sidebar_border = common.rgb(44, 44, 54);
const content_bg = common.rgb(18, 18, 22);
const text_primary = common.rgb(242, 242, 248);
const text_muted = common.rgb(164, 164, 180);
const text_dim = common.rgb(116, 116, 134);
const active_bg = common.rgb(47, 129, 247);
const hover_bg = common.rgb(38, 38, 48);
const badge_bg = common.rgb(36, 36, 46);
const scrollbar_track = common.rgb(24, 24, 29);
const scrollbar_thumb = common.rgb(66, 68, 82);
const scrollbar_thumb_hover = common.rgb(100, 104, 124);
const scrollbar_thumb_active = common.rgb(132, 138, 162);

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var worker_io = try ui.WorkerIo.init(allocator, init.io, .{});
    defer worker_io.deinit();

    const host = try HostType.create(allocator, .{
        .title = "Minecode UI — Examples Gallery",
        .width = 1140,
        .height = 760,
        .min_width = 640,
        .min_height = 420,
        .resizable = true,
    });
    defer host.destroy();
    host.clear_color = content_bg;

    worker_io.setWake(.{ .context = host, .notify = GuiGallery.wakeFromWorker });
    defer worker_io.setWake(null);

    var app = GuiGallery{
        .allocator = allocator,
        .host = host,
        .worker_io = &worker_io,
    };
    app.initItems();
    defer app.deinit();

    host.window().setAnimationScheduler(.{ .context = &app, .schedule = GuiGallery.scheduleAnimation });
    defer host.window().setAnimationScheduler(null);
    defer host.app.wakeAfter(null);

    host.setEventHook(.{
        .context = &app,
        .before_event = GuiGallery.beforeEvent,
        .after_event = GuiGallery.afterEvent,
    });
    defer host.setEventHook(null);

    try app.openSelected();
    _ = try host.renderFrame();
    host.run();
}

const NavItemContext = struct {
    gallery: *GuiGallery,
    index: usize,
};

const GuiGallery = struct {
    allocator: Allocator,
    host: *HostType,
    worker_io: *ui.WorkerIo,
    selected: usize = 0,
    selected_tab: usize = 0,
    hovered: ?usize = null,
    nav_scroll: ui.ScrollView = undefined,
    has_nav_scroll: bool = false,
    saved_scroll_px: f64 = 0.0,
    scene: ?common.Example = null,
    item_nodes: [entries.len]?*ui.Node = @splat(null),
    item_contexts: [entries.len]NavItemContext = undefined,
    tab_contexts: [max_tabs]NavItemContext = undefined,
    animation_scheduled: bool = false,
    spinner_delay_ms: ?u64 = null,
    last_image_generation: u64 = 0,
    pending_select: ?usize = null,
    pending_tab: ?usize = null,

    fn initItems(self: *GuiGallery) void {
        for (&self.item_contexts, 0..) |*ctx, idx| {
            ctx.* = .{ .gallery = self, .index = idx };
        }
        for (&self.tab_contexts, 0..) |*ctx, idx| {
            ctx.* = .{ .gallery = self, .index = idx };
        }
    }

    fn deinit(self: *GuiGallery) void {
        self.destroyScene();
    }

    fn destroyScene(self: *GuiGallery) void {
        if (self.scene) |scene| {
            if (scene.shutdown) |shutdown| shutdown(scene.context);
            if (scene.deinit) |destroy| destroy(scene.context);
        }
        self.scene = null;
    }

    fn wakeFromWorker(context: *anyopaque) void {
        const host: *HostType = @ptrCast(@alignCast(context));
        host.app.wake();
    }

    fn scheduleAnimation(context: *anyopaque, delay_ms: ?u64) void {
        const self: *GuiGallery = @ptrCast(@alignCast(context));
        self.animation_scheduled = delay_ms != null;
        self.spinner_delay_ms = delay_ms;
        self.syncWakeTimer();
    }

    fn syncWakeTimer(self: *GuiGallery) void {
        const worker_ms: ?u64 = if (self.worker_io.nextTimeoutMs(-1)) |ms|
            @intCast(@max(ms, 0))
        else
            null;
        const delay_ms: ?u64 = if (self.spinner_delay_ms) |s|
            (if (worker_ms) |w| @min(s, w) else s)
        else
            worker_ms;
        self.host.app.wakeAfter(delay_ms);
    }

    fn sidebarWidth(self: *const GuiGallery) f32 {
        const vp_w: f32 = @floatCast(self.host.document().viewport.width.toFloat());
        return @min(sidebar_width_px, @max(vp_w * 0.4, 0.0));
    }

    fn listViewportHeight(self: *const GuiGallery) f32 {
        const vp_h: f32 = @floatCast(self.host.document().viewport.height.toFloat());
        return @max(vp_h - header_height_px - footer_height_px, 0.0);
    }

    fn listContentHeight() f32 {
        return list_pad_top_px + @as(f32, @floatFromInt(entries.len)) * item_step_px - item_gap_px + list_pad_bottom_px;
    }

    fn ensureSelectedVisible(self: *GuiGallery) void {
        if (!self.has_nav_scroll) return;
        const top: f64 = list_pad_top_px + @as(f64, @floatFromInt(self.selected)) * item_step_px;
        const bottom: f64 = top + item_height_px;
        _ = self.nav_scroll.ensureVisiblePx(top, bottom, 4.0);
        self.saved_scroll_px = self.nav_scroll.scrollPxY();
    }

    fn contentSize(self: *const GuiGallery) common.Size {
        const vp = self.host.document().viewport;
        const entry = entries[self.selected];
        const sw = self.sidebarWidth();
        const tab_h: f64 = if (entry.tabs.len > 0) tab_bar_height_px else 0.0;
        const pad_x: f64 = if (entry.full_bleed) 0.0 else stage_pad_x_px * 2.0;
        const pad_y: f64 = if (entry.full_bleed) 0.0 else stage_pad_y_px * 2.0;
        const content_w_px = @max(vp.width.toFloat() - sw - pad_x, 1.0);
        const content_h_px = @max(vp.height.toFloat() - page_header_height_px - tab_h - pad_y, 1.0);
        const cell_w = @max(vp.cell_width.toFloat(), 1.0);
        const cell_h = @max(vp.cell_height.toFloat(), 1.0);
        return .{
            .width = @max(@as(usize, @intFromFloat(@floor(content_w_px / cell_w))), 1),
            .height = @max(@as(usize, @intFromFloat(@floor(content_h_px / cell_h))), 1),
            .cell = .{
                .width_px = @max(1, @as(u16, @intFromFloat(@round(cell_w)))),
                .height_px = @max(1, @as(u16, @intFromFloat(@round(cell_h)))),
            },
        };
    }

    fn openSelected(self: *GuiGallery) !void {
        if (self.has_nav_scroll) self.saved_scroll_px = self.nav_scroll.scrollPxY();
        self.animation_scheduled = false;
        self.spinner_delay_ms = null;
        self.host.app.wakeAfter(null);
        self.host.document().clear();
        self.last_image_generation = self.host.document().images.generation;
        self.has_nav_scroll = false;
        self.destroyScene();

        const entry = entries[self.selected];
        const opener = if (entry.tabs.len > 0)
            entry.tabs[@min(self.selected_tab, entry.tabs.len - 1)].open
        else
            entry.open;
        self.scene = try opener(self.allocator);
        if (self.scene) |scene| {
            if (scene.provide_io) |provide| provide(scene.context, self.worker_io.io());
        }
        try self.rebuild();
        self.ensureSelectedVisible();
        self.syncWakeTimer();
    }

    fn selectIndex(self: *GuiGallery, index: usize) !void {
        const next = @min(index, entries.len - 1);
        if (next == self.selected) return;
        self.selected = next;
        self.selected_tab = 0;
        self.hovered = null;
        try self.openSelected();
    }

    fn selectTab(self: *GuiGallery, tab_index: usize) !void {
        const entry = entries[self.selected];
        if (entry.tabs.len == 0) return;
        const next = @min(tab_index, entry.tabs.len - 1);
        if (next == self.selected_tab) return;
        self.selected_tab = next;
        try self.openSelected();
    }

    fn onTabMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.button != .left) return;
        const tab_ctx: *NavItemContext = @ptrCast(@alignCast(context orelse return));
        tab_ctx.gallery.pending_tab = tab_ctx.index;
        event.preventDefault();
        event.stopPropagation();
    }

    fn applyItemStyles(self: *GuiGallery) void {
        for (self.item_nodes, 0..) |maybe_node, index| {
            const node = maybe_node orelse continue;
            const active = index == self.selected;
            const hovered = !active and self.hovered == index;
            var style = node.style();
            style.background = if (active)
                active_bg
            else if (hovered)
                hover_bg
            else
                null;
            style.color = if (active)
                common.rgb(255, 255, 255)
            else if (hovered)
                text_primary
            else
                text_muted;
            style.bold = active;
            node.setStyle(style) catch {};
        }
    }

    fn onNavScroll(context: ?*anyopaque, _: usize, _: usize) void {
        const self: *GuiGallery = @ptrCast(@alignCast(context orelse return));
        if (self.has_nav_scroll) self.saved_scroll_px = self.nav_scroll.scrollPxY();
    }

    fn onItemMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.button != .left) return;
        const item_ctx: *NavItemContext = @ptrCast(@alignCast(context orelse return));
        // Defer scene switch until after DOM mouse dispatch finishes so the
        // current tree is never cleared mid-dispatch.
        item_ctx.gallery.pending_select = item_ctx.index;
        event.preventDefault();
        event.stopPropagation();
    }

    fn onItemMouseEnter(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const item_ctx: *NavItemContext = @ptrCast(@alignCast(context orelse return));
        if (item_ctx.gallery.hovered != item_ctx.index) {
            item_ctx.gallery.hovered = item_ctx.index;
            item_ctx.gallery.applyItemStyles();
        }
    }

    fn onItemMouseLeave(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const item_ctx: *NavItemContext = @ptrCast(@alignCast(context orelse return));
        if (item_ctx.gallery.hovered == item_ctx.index) {
            item_ctx.gallery.hovered = null;
            item_ctx.gallery.applyItemStyles();
        }
    }

    fn rebuild(self: *GuiGallery) !void {
        if (self.has_nav_scroll) self.saved_scroll_px = self.nav_scroll.scrollPxY();

        const doc = self.host.document();
        doc.clear();
        self.has_nav_scroll = false;
        self.item_nodes = @splat(null);

        const vp = doc.viewport;
        const vp_w: f32 = @floatCast(vp.width.toFloat());
        const vp_h: f32 = @floatCast(vp.height.toFloat());
        const sw = self.sidebarWidth();
        const nav_inner_w: f32 = @max(sw - 1.0, 0.0);
        const content_w_px = @max(vp_w - sw, 0.0);
        const list_h_px = self.listViewportHeight();

        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .px = 0 },
            .top = .{ .px = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .background = content_bg,
            .overflow = .hidden,
        });
        doc.setRoot(root);

        // Left navigation sidebar (content-box: width + 1px right border = sw).
        const nav = try common.addBox(doc, root, .{
            .position = .absolute,
            .left = .{ .px = 0 },
            .top = .{ .px = 0 },
            .width = .{ .px = nav_inner_w },
            .height = .{ .px = vp_h },
            .background = sidebar_bg,
            .border = .{ .right = 1, .unit = .px },
            .border_color = sidebar_border,
            .font_family = .system_ui,
            .font_size = 13.0,
            .overflow = .hidden,
        });

        // Sidebar header (subtract horizontal padding & bottom border for content-box).
        const header_pad_x: f32 = 14.0;
        const header = try common.addBox(doc, nav, .{
            .position = .absolute,
            .left = .{ .px = 0 },
            .top = .{ .px = 0 },
            .width = .{ .px = @max(nav_inner_w - header_pad_x * 2.0, 0.0) },
            .height = .{ .px = @max(header_height_px - 1.0, 0.0) },
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .justify_content = .space_between,
            .padding = .{ .left = header_pad_x, .right = header_pad_x, .unit = .px },
            .border = .{ .bottom = 1, .unit = .px },
            .border_color = sidebar_border,
        });
        _ = try common.addText(doc, header, "Examples", .{
            .color = text_primary,
            .bold = true,
            .font_family = .system_ui,
            .font_size = 13.5,
        });

        var count_buf: [16]u8 = undefined;
        const count_str = std.fmt.bufPrint(&count_buf, "{d}", .{entries.len}) catch "";
        const badge = try common.addBox(doc, header, .{
            .flex_shrink = 0,
            .padding = .{ .top = 2, .bottom = 2, .left = 7, .right = 7, .unit = .px },
            .border_radius = ui.style.CornerRadiiDecl.all(8),
            .background = badge_bg,
            .font_family = .system_ui,
            .font_size = 11.5,
        });
        _ = try common.addText(doc, badge, count_str, .{
            .color = text_muted,
        });

        // ScrollView-backed navigation list.
        if (list_h_px > 1.0 and nav_inner_w > 1.0) {
            const cell_w: f32 = @max(1.0, @as(f32, @floatCast(vp.cell_width.toFloat())));
            const cell_h: f32 = @max(1.0, @as(f32, @floatCast(vp.cell_height.toFloat())));
            const content_h_px = listContentHeight();
            const cols: usize = @max(1, @as(usize, @intFromFloat(@ceil(nav_inner_w / cell_w))));
            const rows: usize = @max(1, @as(usize, @intFromFloat(@floor(list_h_px / cell_h))));
            const content_rows: usize = @max(1, @as(usize, @intFromFloat(@ceil(content_h_px / cell_h))));

            try self.nav_scroll.init(doc, nav, .{
                .left_px = 0,
                .top_px = header_height_px,
                .width_px = nav_inner_w,
                .height_px = list_h_px,
                .content_height_px = content_h_px,
                .width = cols,
                .height = rows,
                .content_height = content_rows,
                .scrollbar = true,
                .round_thumb = true,
                .background = sidebar_bg,
                .track_color = scrollbar_track,
                .thumb_color = scrollbar_thumb,
                .thumb_hover_color = scrollbar_thumb_hover,
                .thumb_active_color = scrollbar_thumb_active,
                .on_scroll = .{ .context = self, .callback = onNavScroll },
            });
            self.has_nav_scroll = true;
            _ = self.nav_scroll.scrollToPxY(self.saved_scroll_px);

            const list_vp_w = self.nav_scroll.guiViewportWidthPx();
            const pill_content_w = @max(list_vp_w - item_margin_x_px * 2.0 - item_pad_x_px * 2.0, 0.0);
            const list_content = self.nav_scroll.contentNode();
            for (entries, 0..) |entry, index| {
                const top = list_pad_top_px + @as(f32, @floatFromInt(index)) * item_step_px;
                const item = try common.addBox(doc, list_content, .{
                    .position = .absolute,
                    .left = .{ .px = item_margin_x_px },
                    .top = .{ .px = top },
                    .width = .{ .px = pill_content_w },
                    .height = .{ .px = item_height_px },
                    .display = .flex,
                    .flex_direction = .row,
                    .align_items = .center,
                    .padding = .{ .left = item_pad_x_px, .right = item_pad_x_px, .unit = .px },
                    .border_radius = ui.style.CornerRadiiDecl.all(6),
                    .font_family = .system_ui,
                    .font_size = 13.0,
                    .white_space = .nowrap,
                    .overflow = .hidden,
                    .pointer = .pointer,
                });
                _ = try item.appendText(entry.title);
                try item.addEventListener(.{
                    .context = &self.item_contexts[index],
                    .mouse_down = onItemMouseDown,
                    .mouse_enter = onItemMouseEnter,
                    .mouse_leave = onItemMouseLeave,
                });
                self.item_nodes[index] = item;
            }
            self.applyItemStyles();
        }

        // Sidebar footer hint (subtract horizontal padding & top border for content-box).
        if (vp_h >= header_height_px + footer_height_px) {
            const footer_pad_x: f32 = 12.0;
            const footer = try common.addBox(doc, nav, .{
                .position = .absolute,
                .left = .{ .px = 0 },
                .top = .{ .px = vp_h - footer_height_px },
                .width = .{ .px = @max(nav_inner_w - footer_pad_x * 2.0, 0.0) },
                .height = .{ .px = @max(footer_height_px - 1.0, 0.0) },
                .display = .flex,
                .flex_direction = .row,
                .align_items = .center,
                .padding = .{ .left = footer_pad_x, .right = footer_pad_x, .unit = .px },
                .border = .{ .top = 1, .unit = .px },
                .border_color = sidebar_border,
                .font_family = .system_ui,
                .font_size = 11.0,
            });
            _ = try common.addText(doc, footer, "⌘[ / ⌘] switch  ·  ⌘Q quit", .{
                .color = text_dim,
                .white_space = .nowrap,
            });
        }

        // Right-hand page: unified header + scene viewport.
        if (content_w_px > 1.0) {
            const entry = entries[self.selected];
            const page_pad_x: f32 = 28.0;
            const page_header = try common.addBox(doc, root, .{
                .position = .absolute,
                .left = .{ .px = sw },
                .top = .{ .px = 0 },
                .width = .{ .px = @max(content_w_px - page_pad_x * 2.0, 0.0) },
                .height = .{ .px = @max(page_header_height_px - 20.0 - 14.0 - 1.0, 0.0) },
                .display = .flex,
                .flex_direction = .column,
                .justify_content = .center,
                .padding = .{ .top = 20, .right = page_pad_x, .bottom = 14, .left = page_pad_x, .unit = .px },
                .border = .{ .bottom = 1, .unit = .px },
                .border_color = sidebar_border,
                .background = content_bg,
                .overflow = .hidden,
            });
            const heading_el = try doc.createElement(.h1);
            try heading_el.setStyle(.{
                .margin = .{ .bottom = .{ .px = 4 } },
                .color = text_primary,
                .font_family = .system_ui,
                .white_space = .nowrap,
                .flex_shrink = 0,
            });
            _ = try heading_el.appendText(entry.heading);
            _ = try page_header.appendChild(heading_el);

            const sub_el = try doc.createElement(.h3);
            try sub_el.setStyle(.{
                .color = text_muted,
                .font_family = .system_ui,
                .font_size = 13.5,
                .font_weight = .normal,
                .bold = false,
                .white_space = .nowrap,
                .flex_shrink = 0,
            });
            _ = try sub_el.appendText(entry.subtitle);
            _ = try page_header.appendChild(sub_el);

            const tab_h: f32 = if (entry.tabs.len > 0) tab_bar_height_px else 0.0;
            if (entry.tabs.len > 0) {
                const tab_bar = try common.addBox(doc, root, .{
                    .position = .absolute,
                    .left = .{ .px = sw },
                    .top = .{ .px = page_header_height_px },
                    .width = .{ .px = @max(content_w_px - page_pad_x * 2.0, 0.0) },
                    .height = .{ .px = @max(tab_bar_height_px - 1.0, 0.0) },
                    .display = .flex,
                    .flex_direction = .row,
                    .align_items = .center,
                    .gap = ui.GapDecl.allPx(6),
                    .padding = .{ .left = page_pad_x, .right = page_pad_x, .unit = .px },
                    .border = .{ .bottom = 1, .unit = .px },
                    .border_color = sidebar_border,
                    .background = content_bg,
                    .overflow = .hidden,
                });
                const active_tab = @min(self.selected_tab, entry.tabs.len - 1);
                for (entry.tabs, 0..) |tab, tab_idx| {
                    const is_active = tab_idx == active_tab;
                    const tab_btn = try common.addBox(doc, tab_bar, .{
                        .padding = .{ .top = 4, .right = 11, .bottom = 4, .left = 11, .unit = .px },
                        .border = ui.EdgeDecl.allPx(1),
                        .border_color = if (is_active) active_bg else common.rgb(48, 50, 62),
                        .border_radius = ui.style.CornerRadiiDecl.all(6),
                        .background = if (is_active) active_bg else common.rgb(28, 29, 36),
                        .font_family = .system_ui,
                        .font_size = 12.5,
                        .pointer = .pointer,
                        .flex_shrink = 0,
                    });
                    _ = try common.addText(doc, tab_btn, tab.label, .{
                        .color = if (is_active) common.rgb(255, 255, 255) else text_muted,
                        .bold = is_active,
                        .white_space = .nowrap,
                    });
                    try tab_btn.addEventListener(.{
                        .context = &self.tab_contexts[tab_idx],
                        .mouse_down = onTabMouseDown,
                    });
                }
            }

            const stage_x: f32 = sw + (if (entry.full_bleed) 0.0 else stage_pad_x_px);
            const stage_y: f32 = page_header_height_px + tab_h + (if (entry.full_bleed) 0.0 else stage_pad_y_px);
            const stage_w: f32 = @max(content_w_px - (if (entry.full_bleed) 0.0 else stage_pad_x_px * 2.0), 1.0);
            const stage_h: f32 = @max(vp_h - page_header_height_px - tab_h - (if (entry.full_bleed) 0.0 else stage_pad_y_px * 2.0), 1.0);

            const content = try common.addBox(doc, root, .{
                .position = .absolute,
                .left = .{ .px = stage_x },
                .top = .{ .px = stage_y },
                .width = .{ .px = stage_w },
                .height = .{ .px = stage_h },
                .font_family = entry.font_family,
                .font_size = entry.font_size_px,
                .background = content_bg,
                .overflow = .hidden,
            });
            try content.setAttribute("data-gallery-chrome", "1");
            if (self.scene) |scene| {
                try scene.build(scene.context, doc, content, self.contentSize());
            }
        }

        self.host.window().requestPresentation();
    }

    fn isQuitKey(event: ui.KeyEvent) bool {
        if (event.kind != .down) return false;
        if (!(event.mods.meta or event.mods.ctrl) or event.mods.alt) return false;
        return switch (event.key) {
            .char => |ch| ch == 'q' or ch == 'Q',
            else => false,
        };
    }

    fn navStepForKey(self: *const GuiGallery, event: ui.KeyEvent) ?usize {
        if (event.kind != .down) return null;
        const last = entries.len - 1;
        // Global switch shortcuts that work even when a scene owns keyboard focus.
        if (event.mods.meta and !event.mods.ctrl and !event.mods.alt) {
            switch (event.key) {
                .char => |ch| {
                    if (ch == '[') return self.selected -| 1;
                    if (ch == ']') return @min(self.selected + 1, last);
                },
                else => {},
            }
        }
        if (event.mods.alt and !event.mods.ctrl and !event.mods.meta) {
            return switch (event.key) {
                .up => self.selected -| 1,
                .down => @min(self.selected + 1, last),
                .home => 0,
                .end => last,
                else => null,
            };
        }
        if (self.scene) |scene| {
            if (scene.wants_keys) return null;
        }
        if (event.mods.meta or event.mods.ctrl or event.mods.alt) return null;
        const page = @max(@as(usize, @intFromFloat(@floor(self.listViewportHeight() / item_step_px))), 1);
        return switch (event.key) {
            .up => self.selected -| 1,
            .down => @min(self.selected + 1, last),
            .page_up => self.selected -| page,
            .page_down => @min(self.selected + page, last),
            .home => 0,
            .end => last,
            else => null,
        };
    }

    fn beforeEvent(context: *anyopaque, os_event: ui.platform.types.OsEvent) bool {
        const self: *GuiGallery = @ptrCast(@alignCast(context));
        switch (os_event) {
            .key => |key_ev| {
                if (isQuitKey(key_ev)) {
                    self.host.stop();
                    return true;
                }
                if (key_ev.kind == .down) {
                    if (self.scene) |scene| {
                        if (scene.overlay) |overlay| {
                            if (overlay.key_down) |handler| {
                                var copy = key_ev;
                                if (handler(overlay.context, &copy)) {
                                    self.host.window().requestPresentation();
                                    return true;
                                }
                            }
                        }
                    }
                    if (self.navStepForKey(key_ev)) |next| {
                        self.selectIndex(next) catch {};
                        return true;
                    }
                }
            },
            .mouse => |mouse_ev| {
                if (self.scene) |scene| {
                    if (scene.overlay) |overlay| {
                        if (overlay.mouse) |handler| {
                            var copy = mouse_ev;
                            if (handler(overlay.context, &copy)) {
                                self.host.window().requestPresentation();
                                return true;
                            }
                        }
                    }
                }
            },
            else => {},
        }
        return false;
    }

    fn afterEvent(context: *anyopaque, os_event: ui.platform.types.OsEvent) void {
        const self: *GuiGallery = @ptrCast(@alignCast(context));
        if (self.pending_select) |next| {
            self.pending_select = null;
            self.pending_tab = null;
            self.selectIndex(next) catch {};
            return;
        }
        if (self.pending_tab) |next_tab| {
            self.pending_tab = null;
            self.selectTab(next_tab) catch {};
            return;
        }
        switch (os_event) {
            .resize => {
                self.rebuild() catch {};
            },
            .key => |key_ev| {
                if (key_ev.kind == .down) {
                    if (self.scene) |scene| {
                        if (scene.rebuild_after_event) self.rebuild() catch {};
                    }
                }
            },
            .mouse => |mouse_ev| {
                const in_sidebar = mouse_ev.has_client_coords and mouse_ev.client_x < self.sidebarWidth();
                if (!in_sidebar and mouse_ev.kind != .move) {
                    if (self.scene) |scene| {
                        if (scene.rebuild_after_event) self.rebuild() catch {};
                    }
                }
            },
            .composition => {
                if (self.scene) |scene| {
                    if (scene.rebuild_after_event) self.rebuild() catch {};
                }
            },
            .redraw => {
                self.syncWakeTimer();
            },
            .wake => {
                var worker_ran = false;
                while (self.worker_io.dispatch()) worker_ran = true;
                var need_present = worker_ran;
                if (self.animation_scheduled) {
                    self.animation_scheduled = false;
                    self.spinner_delay_ms = null;
                    self.host.window().tickAnimations();
                    need_present = true;
                }
                const image_gen = self.host.document().images.generation;
                if (worker_ran and image_gen != self.last_image_generation and std.mem.eql(u8, entries[self.selected].title, "image")) {
                    self.last_image_generation = image_gen;
                    self.rebuild() catch {};
                } else if (need_present) {
                    self.host.window().requestPresentation();
                }
                self.syncWakeTimer();
            },
            else => {},
        }
    }
};
