// Port of the portable state in
// `src/vs/workbench/browser/parts/sidebar/sidebarPart.ts`, plus the terminal
// side bar title view.
//
// Upstream `SidebarPart` extends `AbstractPaneCompositePart`: it clamps its
// width, reports a preferred width from the active viewlet, keeps the activity
// bar position (`workbench.activityBar.location`), moves the activity bar into
// the side bar for the top/bottom positions, delegates the pinned/visible view
// container ids to the activity bar when the side bar does not host the
// composite bar, and renders a title area with the active viewlet's title label
// and actions. The browser class also owns DOM sashes, menus, storage and
// drag-and-drop; the terminal part keeps the state, the title chrome and the
// hit testing.
//
// Terminal adaptation: the title area is one cell row built with the `ui` DOM
// (a `Document` painted through a `Surface`), like the panel title. The title
// label is uppercased (`text-transform: uppercase` upstream). The activity bar
// at the top/bottom becomes a one-row icon composite bar in the side bar
// header/footer; there is no horizontal activity bar widget because a cell row
// already is one. Its active-item border is represented by the active
// foreground rather than an underlined glyph. The 1px theme borders around the title/header/footer have no
// cell equivalent and are not painted; the terminal draws part borders as
// single-cell dividers in the workbench layout. The active viewlet settings key
// (`workbench.sidebar.activeviewletid`, WORKSPACE scope) is restored by Layout
// through the native workspace storage adapter. `focusActivityBar`,
// browser boundary sash classes and the activity bar visibility action need a
// focus model, browser classes and configuration writes. The workbench grid
// owns the draggable terminal sash.

const std = @import("std");
const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
const Allocator = std.mem.Allocator;
const ListSearchController = @import("../../../../platform/list/browser/listSearch.zig").Controller;
const view_pane = @import("../views/viewPane.zig");
const pane = @import("../paneCompositePart.zig");
const activity_bar_mod = @import("../activitybar/activitybarPart.zig");
const layout_service = @import("../../../services/layout/browser/layoutService.zig");
const workbench_layout = @import("../../layout.zig");
const theme_colors_mod = @import("../../themeColors.zig");
const views = @import("../../../common/views.zig");
const ui = @import("ui");

pub const Position = layout_service.Position;
pub const ActivityBarPosition = layout_service.ActivityBarPosition;
pub const CompositeBarPosition = pane.CompositeBarPosition;

const ViewPaneContainer = @import("../views/viewPaneContainer.zig").ViewPaneContainer;
const DropDestination = @import("../views/viewPaneContainer.zig").DropDestination;
const config_keys = @import("../../../../platform/configuration/common/configuration.zig");
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

const Part = @import("../../part.zig").Part;

pub const SidebarPart = struct {
    // Size the default in logical cells, independent of the terminal's
    // backing pixel ratio. Compact sash minimums are separate constraints.
    pub const default_width = 300 / ui.image.fallback_cell_size.width_px;

    io: std.Io,
    base: Part,
    allocator: Allocator,
    view_pane_containers: std.StringHashMapUnmanaged(ContainerRegistration) = .empty,
    pane: pane.PaneCompositePart,
    /// Layout visibility, like `layoutService.isVisible(Parts.SIDEBAR_PART)`.
    visible: bool = false,
    focused: bool = false,
    always_show_header_actions: bool = false,
    width: usize = default_width,
    position: Position = .left,
    /// Upstream `minimumWidth` is 170 px; the terminal minimum is 10 cells.
    minimum_width: usize = layout_service.widthInCells(170),
    maximum_width: usize = std.math.maxInt(usize),
    /// Port of `SidebarPart.activeViewletSettingsKey`.
    active_viewlet_settings_key: []const u8 = "workbench.sidebar.activeviewletid",
    /// `workbench.activityBar.location` / `workbench.activityBar.autoHide`.
    activity_bar_position: ActivityBarPosition = .default,
    activity_bar_auto_hide: bool = false,
    /// The workbench's activity bar (upstream the side bar creates it). Used for
    /// the pinned/visible id fallbacks when the side bar does not host the
    /// composite bar.
    activity_bar: ?*activity_bar_mod.ActivityBarPart = null,
    prepare: ?struct {
        context: *anyopaque,
        run: *const fn (*anyopaque) anyerror!void,
    } = null,
    /// One-row title chrome. `title` holds the title label and the actions,
    /// `bar` holds the top/bottom activity bar composite bar.
    title_nodes: std.ArrayList(TitleNode),
    bar_element: ?*ui.Node = null,
    bar_nodes: std.ArrayList(TitleNode),
    view_menus: ?*SidebarViewMenus = null,
    layout_service_api: ?layout_service.IWorkbenchLayoutService = null,
    list_search: ?*ListSearchController = null,
    geometry: ?*const ?@import("../../layout.zig").TerminalGeometry = null,
    layout_manager: ?*workbench_layout.Layout = null,
    palette: ?*const ?*theme_colors_mod.ThemeColors = null,
    rendering: bool = false,
    render_again: bool = false,
    /// Inputs used to build the retained title and composite-bar elements.
    title_signature: ?u64 = null,
    bar_signature: ?u64 = null,

    const ContainerRegistration = pane.ContainerRegistration;

    /// A painted title element: a title action or a composite-bar item.
    pub const TitleNode = struct {
        id: []const u8,
        node: *ui.Node,
    };

    pub const Hit = union(enum) {
        action: []const u8,
        composite: []const u8,
    };

    /// One-row title (the upstream 35 px title area).
    pub const title_height: usize = 1;
    /// One-row activity bar composite bar in the header/footer.
    pub const bar_height: usize = 1;

    pub fn init(allocator: Allocator, io: std.Io) SidebarPart {
        var base = Part.init(allocator, .sidebar, SidebarPart);
        base.create_title_area = createTitleArea;
        base.create_content_area = createContentArea;
        base.layout_contents = layoutContents;
        return .{
            .base = base,
            .io = io,
            .allocator = allocator,
            .pane = pane.PaneCompositePart.init(
                allocator,
                "workbench.contributions.viewlets",
                "workbench.parts.sidebar",
                .sidebar,
            ),
            .title_nodes = .empty,
            .bar_nodes = .empty,
        };
    }

    fn onTitleMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SidebarPart = @ptrCast(@alignCast(context.?));
        if (event.button == .right) {
            event.preventDefault();
            const menus = self.view_menus orelse return;
            const container = self.getViewPaneContainer(self.pane.active_id orelse return) orelse return;
            menus.show(container, .container, null, .mouse(event)) catch {};
        } else if (event.button == .left) {
            event.preventDefault();
            for (self.title_nodes.items) |entry| if (entry.node.contains(event.target)) return;
            if (self.layout_service_api) |service| service.focusPart(.sidebar);
        }
    }

    fn onActionClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *SidebarPart = @ptrCast(@alignCast(context.?));
        const node = event.current_target orelse return;
        const menus = self.view_menus orelse return;
        menus.runTitleAction(node.getAttribute("data-command") orelse return, .rect(node.boundingRect(), false));
    }

    fn createTitleArea(base: *Part, parent: *ui.Node) !*ui.Node {
        const self: *SidebarPart = @fieldParentPtr("base", base);
        const doc = parent.ownerDocument();
        _ = try doc.registerSheet(view_pane.css.sheet);
        const node = try parent.appendChild(try doc.createElement(.div));
        try node.addEventListener(.{ .context = self, .mouse_down = onTitleMouseDown });
        return node.retain();
    }

    fn createContentArea(base: *Part, parent: *ui.Node) !*ui.Node {
        const self: *SidebarPart = @fieldParentPtr("base", base);
        const content = try self.pane.createContentArea(parent);
        if (self.list_search) |controller| try content.addEventListener(.{
            .context = controller,
            .capture = true,
            .key_down = ListSearchController.onKeyDown,
        });
        try content.addEventListener(.{ .context = self, .capture = true, .key_down = onContentKey, .mouse_down = onContentPress });
        return content;
    }

    // Focus the part before the target chooses a field or list. A press
    // within the focused part must preserve the current search field.
    fn onContentPress(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *SidebarPart = @ptrCast(@alignCast(ctx.?));
        if (self.focused) return;
        if (self.layout_service_api) |service| service.focusPart(.sidebar);
    }

    // Terminal aliases for opening the numbered activities. Capture before
    // an input in the active view can interpret the digit as text.
    fn onContentKey(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *SidebarPart = @ptrCast(@alignCast(ctx.?));
        // A fixed search input consumes Escape itself. Give the view a
        // chance to clear it or return from the list before leaving the part.
        if (event.key == .escape) {
            const container = self.getViewPaneContainer(self.pane.active_id orelse return) orelse return;
            if (container.fixed_header == null and container.header_press == null) return;
            if (!(container.handleKey(event) catch false)) {
                const service = self.layout_service_api orelse return;
                service.focusPart(.editor);
            }
            event.preventDefault();
            event.stopPropagation();
            return;
        }
        const bar = self.activity_bar orelse return;
        const panes = bar.panes orelse return;
        const index = if (event.mods.alt and !event.mods.ctrl and !event.mods.shift and
            event.key == .char and event.key.char >= '1' and event.key.char <= '9')
            event.key.char - '1'
        else if (self.pane.activeContainer()) |active| blk: {
            if (active.firstChild() != null or (event.key != .up and event.key != .down)) return;
            break :blk bar.next(bar.activeIndex() orelse 0, if (event.key == .up) -1 else 1);
        } else return;
        event.preventDefault();
        event.stopPropagation();
        const activity = bar.activityAtVisibleIndex(index) orelse return;
        _ = panes.openPaneComposite(activity.id, .sidebar, true) catch {};
    }

    fn onHeaderAction(context: *anyopaque, container: *ViewPaneContainer, result: @import("../views/viewPaneContainer.zig").HeaderEvent, event: *ui.MouseEvent) void {
        const self: *SidebarPart = @ptrCast(@alignCast(context));
        const menus = self.view_menus orelse return;
        switch (result) {
            .handled => {},
            .action => |id| menus.runTitleAction(id, .mouse(event)),
            .context_menu => |id| menus.show(container, .header, id, .mouse(event)) catch {},
        }
    }

    fn onHeaderDrop(context: *anyopaque, container: *ViewPaneContainer, event: *ui.MouseEvent) bool {
        const self: *SidebarPart = @ptrCast(@alignCast(context));
        const menus = self.view_menus orelse return false;
        const destination = self.dropDestination(self.base.bounds orelse return false, event.x, event.y);
        const press = container.header_press orelse return false;
        if (!container.handleHeaderDrop(event, destination, menus.descriptors)) return false;
        if (event.kind == .up) {
            if (destination) |target| self.openMovedView(target.container, press.id) catch {};
        }
        return true;
    }

    // A terminal drop on an activity and the Move View menu action both
    // reveal the destination. A descriptor change alone must not steal focus.
    fn openMovedView(self: *SidebarPart, destination: *ViewPaneContainer, id: []const u8) !void {
        if (try self.openPaneCompositeWithFocus(destination.model.container.id, true)) destination.setActive(id);
    }

    pub fn registerViewPaneContainer(self: *SidebarPart, container: *ViewPaneContainer) !void {
        const binding = try ContainerRegistration.init(&self.pane, container, self, onTitleAreaUpdate);
        errdefer binding.dispose();
        try self.view_pane_containers.putNoClobber(self.allocator, container.model.container.id, binding);
        errdefer _ = self.view_pane_containers.remove(container.model.container.id);
        container.always_show_header_actions = self.always_show_header_actions;
        try self.pane.registerViewPaneContainer(container);
        container.header_host = .{ .context = self, .action = onHeaderAction, .drop = onHeaderDrop };
        container.setVisible(self.visible and self.pane.active_id != null and std.mem.eql(u8, self.pane.active_id.?, container.model.container.id));
        self.updateTitleArea();
    }

    pub fn unregisterViewPaneContainer(self: *SidebarPart, container: *ViewPaneContainer) void {
        self.pane.unregisterBody(container.model.container.id);
        container.setVisible(false);
        container.header_host = null;
        if (self.view_pane_containers.fetchRemove(container.model.container.id)) |registration| registration.value.dispose();
    }

    /// Mounts the view model and its native view-pane container together.
    /// Registration and allocation unwind in the reverse order on failure.
    pub fn createViewPaneContainer(
        self: *SidebarPart,
        descriptors: *@import("../../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService,
        model: *@import("../../../services/views/common/viewContainerModel.zig").ViewContainerModel,
        panes: ?[]const @import("../views/viewPaneContainer.zig").Pane,
    ) !*ViewPaneContainer {
        try descriptors.registerViewContainerModel(model);
        errdefer descriptors.unregisterViewContainerModel(model);
        const container = try ViewPaneContainer.init(self.allocator, self.io, model, panes);
        errdefer {
            container.deinit();
            self.allocator.destroy(container);
        }
        try self.registerViewPaneContainer(container);
        return container;
    }

    pub fn disposeViewPaneContainer(
        self: *SidebarPart,
        descriptors: *@import("../../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService,
        container: *ViewPaneContainer,
    ) void {
        self.unregisterViewPaneContainer(container);
        descriptors.unregisterViewContainerModel(container.model);
        container.deinit();
        self.allocator.destroy(container);
    }

    pub fn getViewPaneContainer(self: *const SidebarPart, id: []const u8) ?*ViewPaneContainer {
        return if (self.view_pane_containers.get(id)) |registration| registration.container else null;
    }

    pub fn dropDestination(self: *const SidebarPart, sidebar_rect: ui.Rect, x: usize, y: usize) ?DropDestination {
        if (self.activity_bar) |bar| {
            if (activity_bar_mod.actionAt(bar, x, y)) |action| {
                return .{
                    .container = self.getViewPaneContainer(action.getAttribute("data-activity").?) orelse return null,
                    .rect = action.boundingRect(),
                };
            }
        }
        const hit = hitTest(self, x, y) orelse return null;
        if (hit != .composite) return null;
        return .{
            .container = self.getViewPaneContainer(hit.composite) orelse return null,
            .rect = compositeItemRect(self, sidebar_rect, hit.composite) orelse return null,
        };
    }

    pub fn deinit(self: *SidebarPart) void {
        if (self.list_search) |controller| controller.detachTitle();
        self.base.deinit();
        var registrations = self.view_pane_containers.valueIterator();
        while (registrations.next()) |registration| registration.dispose();
        self.view_pane_containers.deinit(self.allocator);
        if (self.base.title_area) |node| {
            node.remove();
            node.release();
        }
        self.base.title_area = null;
        self.title_nodes.deinit(self.allocator);
        if (self.bar_element) |node| {
            node.remove();
            node.release();
        }
        self.bar_element = null;
        self.bar_nodes.deinit(self.allocator);
        self.pane.deinit();
    }

    pub fn bindActivities(self: *SidebarPart, service: *ActivityService) !void {
        try self.pane.bar.bindActivities(.{ .service = service, .context = self, .changed = onActivityChanged });
    }

    fn onActivityChanged(context: *anyopaque) void {
        const self: *SidebarPart = @ptrCast(@alignCast(context));
        self.bar_signature = null;
        self.requestRender();
    }

    pub fn attachPresentation(self: *SidebarPart, window: *ui.Window, activity_service: *ActivityService, services: anytype) !void {
        try self.bindActivities(activity_service);
        self.list_search = services.list_search;
        self.geometry = &services.layout_service.terminal_geometry;
        self.layout_manager = services.layout_service;
        self.palette = services.palette;
        self.base.ui_window = window;
        self.requestRender();
    }

    fn layoutContents(base: *Part) void {
        const self: *SidebarPart = @fieldParentPtr("base", base);
        self.layoutContent();
        self.requestRender();
    }

    fn layoutContent(self: *SidebarPart) void {
        const controller = self.list_search orelse return;
        const geom = (self.geometry orelse return).* orelse return;
        if (!geom.sidebarShown()) {
            self.pane.layoutComposite(&self.base, null, null);
            return controller.detachTitle();
        }
        const options = self.compositeLayout(geom, (self.palette orelse return).*);
        self.pane.layoutComposite(&self.base, options, placeholderTitle);
        controller.layoutTitle(.{
            .context = self,
            .focus_body = focusListBody,
            .parent = self.pane.content_area orelse return,
            .bounds = self.base.bounds orelse return,
            .title = layout(self, geom.sidebarRect()).title,
            .foreground = options.color("input.foreground", .{ 204, 204, 204 }),
            .background = options.color("input.background", .{ 60, 60, 60 }),
        });
    }

    fn focusListBody(context: *anyopaque) void {
        const self: *SidebarPart = @ptrCast(@alignCast(context));
        if (self.focused and self.visible) self.pane.focusBody();
    }

    fn renderNow(self: *SidebarPart) void {
        if (self.base.ui_window == null) return;
        if (self.rendering) {
            self.render_again = true;
            return;
        }
        self.rendering = true;
        defer self.rendering = false;
        var passes: usize = 0;
        while (passes < 8) : (passes += 1) {
            self.render_again = false;
            self.renderOnce() catch break;
            if (!self.render_again) break;
        }
    }

    pub fn renderForPresentation(self: *SidebarPart) void {
        self.renderNow();
    }

    fn requestRender(self: *SidebarPart) void {
        if (self.base.ui_window) |window| window.requestPresentation();
    }

    fn renderOnce(self: *SidebarPart) !void {
        if (self.base.parent == null) return;
        const manager = self.layout_manager orelse return;
        const geom = manager.terminal_geometry orelse return;
        const rects = geom.workbenchGridLayout();
        const palette = (self.palette orelse return).*;
        const shown = geom.sidebarShown();
        if (shown) {
            const rect = geom.sidebarRect();
            try render(self, rect, palette);
            const options = self.compositeLayout(geom, palette);
            _ = try self.pane.layoutActiveComposite(options);
        }
        const sash_css = @import("../../../../base/browser/ui/sash/sash_css.zig");
        try renderDecorations(
            self,
            shown,
            rects.sidebar,
            rects.sidebar_position,
            geom.part.cell_borders,
            geom.glyphSidebarFrame(),
            manager.isSashHighlighted(.sidebar),
            sash_css.activeColor(if (palette) |colors| colors.sashHoverBorder() else null),
            palette,
            if (self.getViewPaneContainer(self.pane.active_id orelse "")) |container| container.drop_activity else null,
        );
    }

    fn compositeLayout(self: *const SidebarPart, geom: anytype, palette: ?*const theme_colors_mod.ThemeColors) pane.CompositeLayout {
        return .{
            .content = contentRect(self, geom.sidebarRect()),
            .focused = self.focused,
            .palette = palette,
            .cell_borders = geom.part.cell_borders,
        };
    }

    /// Upstream the side bar owns its activity bar instance; the terminal
    /// workbench owns the rail and hands it over for the id fallbacks.
    pub fn attachActivityBar(self: *SidebarPart, bar: *activity_bar_mod.ActivityBarPart) void {
        if (self.activity_bar == bar) return;
        self.activity_bar = bar;
        if (self.layout_service_api) |service| service.layout();
    }

    fn setActiveContainerVisible(self: *SidebarPart, visible: bool) void {
        self.pane.setBodyVisible(visible);
        const id = self.pane.active_id orelse return;
        if (self.getViewPaneContainer(id)) |container| container.setVisible(visible);
    }

    fn focusActiveContainer(self: *SidebarPart, focused: bool) void {
        if (!focused) {
            if (self.list_search) |controller| controller.blur();
        }
        self.pane.setBodyFocused(focused);
        const id = self.pane.active_id orelse return;
        if (self.getViewPaneContainer(id)) |container| container.setFocused(focused);
        if (focused) {
            if (self.list_search) |controller| if (controller.focusInput()) return;
            self.pane.focusBody();
        }
    }

    pub fn focusActiveComposite(self: *SidebarPart) void {
        if (self.list_search) |controller| {
            if (controller.focusInput()) return self.pane.setFocusTarget(true);
        }
        self.pane.focusActiveComposite();
    }

    pub fn setFocused(self: *SidebarPart, focused: bool) void {
        self.focused = focused;
        self.pane.setFocusTarget(focused);
        self.focusActiveContainer(focused and self.visible);
        self.requestRender();
    }

    pub fn setVisible(self: *SidebarPart, visible: bool) !void {
        if (self.visible == visible) return;
        self.visible = visible;
        self.setActiveContainerVisible(visible);
        self.focusActiveContainer(self.focused and visible);
        try self.pane.setVisible(visible);
        try self.base.setVisible(visible);
        try self.base.fireChange();
    }

    pub fn isVisible(self: *const SidebarPart) bool {
        return self.visible;
    }

    pub fn resizeWidth(base: *Part, width: usize) !usize {
        const self: *SidebarPart = @fieldParentPtr("base", base);
        try self.setWidth(width);
        return self.width;
    }

    /// The terminal border is painted on the cell edge when supported.
    /// Glyph borders reserve space inside the sidebar's grid rectangle.
    pub fn innerRect(frame: ui.Rect, cell_borders: bool, position: layout_service.Position) ui.Rect {
        if (cell_borders) return frame;
        if (frame.floatH() >= 14) return ui.Rect.fromFloats(frame.floatX() + 1, frame.floatY() + 1, frame.floatW() - 2, frame.floatH() - 2);
        return ui.Rect.fromFloats(frame.floatX() + @as(f64, if (position == .right) 1 else 0), frame.floatY(), frame.floatW() - 1, frame.floatH());
    }

    pub fn setWidth(self: *SidebarPart, width: usize) !void {
        const clamped = @max(self.minimum_width, @min(width, self.maximum_width));
        if (self.width == clamped) return;
        self.width = clamped;
        try self.base.fireChange();
    }

    pub fn setPosition(self: *SidebarPart, position: Position) !void {
        if (self.position == position) return;
        self.position = position;
        try self.base.fireChange();
    }

    /// Port of `SidebarPart.get preferredWidth`: the active viewlet's optimal
    /// width with a 300 px floor. Both dimensions are terminal columns here.
    pub fn preferredWidth(self: *const SidebarPart, optimal_width: usize) ?usize {
        if (self.pane.active_id == null) return null;
        return @max(default_width, optimal_width);
    }

    pub fn bindConfiguration(self: *SidebarPart, binding: config_keys.IConfigurationService, workspace: *const WorkspaceContextService) !void {
        const settings = layout_service.LayoutSettings;
        try self.base.bindSettings(binding, workspace, SidebarPart, &.{
            settings.activity_bar_location, settings.activity_bar_auto_hide, settings.always_show_header_actions,
        }, struct {
            fn apply(part: *SidebarPart, config: anytype, root: ?[]const u8) !void {
                try part.setLayoutSettings(layout_service.LayoutSettingsValues.load(config, root));
            }
        }.apply);
    }

    /// Applies `workbench.activityBar.location` and
    /// `workbench.activityBar.autoHide`; `SidebarPart.onDidChangeActivityBarLocation`
    /// updates the composite bar and shows/hides the activity bar.
    pub fn setLayoutSettings(self: *SidebarPart, values: layout_service.LayoutSettingsValues) !void {
        if (self.always_show_header_actions != values.always_show_header_actions) {
            self.always_show_header_actions = values.always_show_header_actions;
            var containers = self.view_pane_containers.valueIterator();
            while (containers.next()) |entry| entry.container.always_show_header_actions = self.always_show_header_actions;
        }
        if (self.activity_bar_position == values.activity_bar_location and
            self.activity_bar_auto_hide == values.activity_bar_auto_hide) return;
        self.activity_bar_position = values.activity_bar_location;
        self.activity_bar_auto_hide = values.activity_bar_auto_hide;
        try self.updateCompositeBar();
    }

    /// Port of `SidebarPart.updateCompositeBar` (also called after the view
    /// containers register, like the upstream extension-registration listener).
    pub fn updateCompositeBar(self: *SidebarPart) !void {
        if (try self.pane.setCompositeBar(self.shouldShowCompositeBar(), self.getCompositeBarPosition())) {
            self.layoutContent();
            self.requestRender();
        }
    }

    /// Port of `SidebarPart.shouldShowCompositeBar`.
    pub fn shouldShowCompositeBar(self: *const SidebarPart) bool {
        const position = self.activity_bar_position;
        if (position != .top and position != .bottom) return false;

        // Auto-hide keeps the composite bar hidden while there is at most one
        // visible view container.
        if (self.activity_bar_auto_hide) {
            return self.visibleViewContainerCount() > 1;
        }
        return true;
    }

    /// Port of `SidebarPart.getCompositeBarPosition`.
    pub fn getCompositeBarPosition(self: *const SidebarPart) CompositeBarPosition {
        return switch (self.activity_bar_position) {
            .top => .top,
            .bottom => .bottom,
            .default, .hidden => .title,
        };
    }

    /// Port of `SidebarPart.shouldShowActivityBar`: the activity bar lives in
    /// the side bar (top/bottom) only while the composite bar is hidden.
    pub fn shouldShowActivityBar(self: *const SidebarPart) bool {
        if (self.shouldShowCompositeBar()) return false;
        return self.activity_bar_position != .hidden;
    }

    fn visibleViewContainerCount(self: *const SidebarPart) usize {
        var count: usize = 0;
        for (self.pane.bar.items.items) |item| {
            if (item.visible) count += 1;
        }
        return count;
    }

    pub fn openPaneComposite(self: *SidebarPart, id: []const u8) !bool {
        return self.openPaneCompositeWithFocus(id, true);
    }

    pub fn openPaneCompositeWithFocus(self: *SidebarPart, id: []const u8, focus: bool) !bool {
        if (self.pane.getPaneComposite(id) == null) return false;
        if (self.activity_bar == null) {
            if (self.prepare) |setup| try setup.run(setup.context);
        }
        if (self.layout_service_api) |service| if (!try self.pane.reveal(service)) return true;
        if (self.activity_bar) |bar| _ = try bar.setActive(id);
        if (self.pane.active_id != null and !std.mem.eql(u8, self.pane.active_id.?, id)) {
            self.focusActiveContainer(false);
            self.setActiveContainerVisible(false);
        }
        const opened = try self.pane.openPaneComposite(id, focus);
        if (opened == null) return false;
        if (!self.visible) {
            self.visible = true;
            try self.base.setVisible(true);
            try self.base.fireChange();
        }
        self.setActiveContainerVisible(true);
        // A composite can replace its neighbour without a grid resize.
        // Mount its terminal rows before forwarding focus to the body.
        if (self.pane.placement) |placement| {
            _ = try self.pane.layoutActiveComposite(placement.options);
        }
        if (self.focused) {
            self.pane.setFocusTarget(true);
            self.focusActiveContainer(true);
        }
        self.updateTitleArea();
        if (focus) {
            if (self.layout_service_api) |service| service.focusPart(.sidebar);
        }
        return true;
    }

    fn onTitleAreaUpdate(self: *SidebarPart) !void {
        self.updateTitleArea();
    }

    /// ViewPaneContainer.onTitleAreaUpdate updates the active composite's
    /// toolbar. Standalone composites (such as Search) own their toolbar.
    pub fn updateTitleArea(self: *SidebarPart) void {
        const container = self.getViewPaneContainer(self.pane.active_id orelse return) orelse return;
        const primary = container.mergedTitleActions() catch null;
        self.pane.setTitleActions(primary orelse &.{}, if (container.container_menu_action) |action| &.{action} else &.{}) catch {};
        self.requestRender();
    }

    pub fn activePaneComposite(self: *const SidebarPart) ?pane.PaneCompositeDescriptor {
        return self.pane.getActivePaneComposite();
    }

    pub fn hideActivePaneComposite(self: *SidebarPart) !void {
        self.setActiveContainerVisible(false);
        self.focusActiveContainer(false);
        if (self.visible) {
            self.visible = false;
            try self.base.setVisible(false);
            try self.base.fireChange();
        }
        try self.pane.hideActivePaneComposite();
    }

    pub fn getPinnedPaneCompositeIds(self: *const SidebarPart, allocator: Allocator) ![][]const u8 {
        if (self.shouldShowCompositeBar()) return self.pane.getPinnedPaneCompositeIds(allocator);
        const bar = self.activity_bar orelse return allocator.alloc([]const u8, 0);
        return bar.getPinnedPaneCompositeIds(allocator);
    }

    pub fn getVisiblePaneCompositeIds(self: *const SidebarPart, allocator: Allocator) ![][]const u8 {
        if (self.shouldShowCompositeBar()) return self.pane.getVisiblePaneCompositeIds(allocator);
        const bar = self.activity_bar orelse return allocator.alloc([]const u8, 0);
        return bar.getVisiblePaneCompositeIds(allocator);
    }

    pub fn getPaneCompositeIds(self: *const SidebarPart, allocator: Allocator) ![][]const u8 {
        if (self.shouldShowCompositeBar()) return self.pane.getPaneCompositeIds(allocator);
        const bar = self.activity_bar orelse return allocator.alloc([]const u8, 0);
        return bar.getPaneCompositeIds(allocator);
    }

    /// Port of `SwitchCompositeViewAction`: the next visible composite relative
    /// to the active one, in bar order.
    pub fn switchViewTarget(self: *const SidebarPart, offset: isize, allocator: Allocator) !?[]const u8 {
        const ids = try self.getVisiblePaneCompositeIds(allocator);
        defer allocator.free(ids);
        if (ids.len == 0) return null;
        const active = self.pane.active_id orelse return ids[0];
        for (ids, 0..) |id, index| {
            if (!std.mem.eql(u8, id, active)) continue;
            const len: isize = @intCast(ids.len);
            const next: usize = @intCast(@mod(@as(isize, @intCast(index)) + offset + len, len));
            return ids[next];
        }
        return null;
    }

    /// Registered side-bar containers in pane-composite order.
    pub fn visibleComposites(self: *const SidebarPart, allocator: Allocator) ![]pane.PaneCompositeDescriptor {
        return self.pane.visibleComposites(allocator);
    }

    /// The location this part hosts, for the view-descriptor service.
    pub fn location(_: *const SidebarPart) views.ViewContainerLocation {
        return .sidebar;
    }

    /// Number of chrome rows above/below the content.
    pub fn chromeRows(self: *const SidebarPart) usize {
        const position = self.pane.getCompositeBarPosition();
        var rows: usize = if (self.pane.has_title) SidebarPart.title_height else 0;
        if (position == .top) rows += SidebarPart.bar_height;
        if (position == .bottom) rows += SidebarPart.bar_height;
        return rows;
    }
};

/// The side bar title/header/footer/content rectangles for a part rectangle.
pub const Layout = struct {
    header: ?ui.Rect = null,
    title: ui.Rect,
    content: ui.Rect,
    footer: ?ui.Rect = null,
};

pub fn layout(part: *const SidebarPart, rect: ui.Rect) Layout {
    const x = rect.x.snap();
    const y = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    const position = part.pane.getCompositeBarPosition();

    var top = y;
    var header: ?ui.Rect = null;
    if (position == .top and height > 0) {
        header = ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(top), @floatFromInt(width), @floatFromInt(SidebarPart.bar_height));
        top += SidebarPart.bar_height;
    }

    var title = ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(top), @floatFromInt(width), 0);
    if (part.pane.has_title and top < y + height) {
        title.h = ui.LayoutUnit.fromUsize(SidebarPart.title_height);
        top += SidebarPart.title_height;
    }

    var bottom = y + height;
    var footer: ?ui.Rect = null;
    if (position == .bottom and bottom > top) {
        bottom -= SidebarPart.bar_height;
        footer = ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(bottom), @floatFromInt(width), @floatFromInt(SidebarPart.bar_height));
    }

    return .{
        .header = header,
        .title = title,
        .content = ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(top), @floatFromInt(width), @floatFromInt(bottom -| top)),
        .footer = footer,
    };
}

/// The content area below the title (and above the footer).
pub fn contentRect(part: *const SidebarPart, rect: ui.Rect) ui.Rect {
    return layout(part, rect).content;
}

// ---------------------------------------------------------------------------
// Terminal side bar title view
// ---------------------------------------------------------------------------

fn upperAscii(buf: []u8, text: []const u8) []const u8 {
    const len = @min(buf.len, text.len);
    for (text[0..len], 0..) |ch, index| buf[index] = std.ascii.toUpper(ch);
    return buf[0..len];
}

fn hashText(hasher: *std.hash.Wyhash, text: []const u8) void {
    hasher.update(text);
    hasher.update(&[_]u8{0});
}

fn hashRect(hasher: *std.hash.Wyhash, x: usize, y: usize, w: usize, h: usize) void {
    hasher.update(std.mem.asBytes(&x));
    hasher.update(std.mem.asBytes(&y));
    hasher.update(std.mem.asBytes(&w));
    hasher.update(std.mem.asBytes(&h));
}

fn hashPalette(hasher: *std.hash.Wyhash, palette: ?*const theme_colors_mod.ThemeColors) void {
    const value: usize = if (palette) |p| @intFromPtr(p) else 0;
    hasher.update(std.mem.asBytes(&value));
}

fn sidebarColors(palette: ?*const theme_colors_mod.ThemeColors) struct {
    background: ui.Color,
    title_background: ui.Color,
    title_foreground: ui.Color,
    hover_background: ui.Color,
    bar_background: ui.Color,
    bar_foreground: ui.Color,
    bar_inactive_foreground: ui.Color,
    bar_active_background: ui.Color,
    badge_foreground: ui.Color,
} {
    const side_bar_background = theme_colors_mod.windowBackground(palette);
    const side_bar_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
    if (palette) |colors| {
        const background = side_bar_background;
        const foreground = colors.colorOr("sideBar.foreground", side_bar_foreground);
        return .{
            .background = background,
            .title_background = colors.colorOr("sideBarTitle.background", background),
            .title_foreground = colors.colorOr("sideBarTitle.foreground", foreground),
            .hover_background = colors.color("toolbar.hoverBackground", .{ 48, 48, 52 }),
            .bar_background = colors.colorOr("activityBarTop.background", background),
            .bar_foreground = colors.color("activityBarTop.foreground", .{ 231, 231, 231 }),
            .bar_inactive_foreground = colors.color("activityBarTop.inactiveForeground", .{ 150, 150, 150 }),
            .bar_active_background = colors.colorOr("activityBarTop.activeBackground", colors.colorOr("activityBarTop.background", background)),
            .badge_foreground = colors.color("activityBarBadge.foreground", .{ 250, 200, 80 }),
        };
    }
    return .{
        .background = side_bar_background,
        .title_background = side_bar_background,
        .title_foreground = side_bar_foreground,
        .hover_background = .{ .r = 48, .g = 48, .b = 52 },
        .bar_background = side_bar_background,
        .bar_foreground = .{ .r = 231, .g = 231, .b = 231 },
        .bar_inactive_foreground = .{ .r = 150, .g = 150, .b = 150 },
        .bar_active_background = side_bar_background,
        .badge_foreground = .{ .r = 250, .g = 200, .b = 80 },
    };
}

/// Updates the active viewlet title and actions in the retained title area.
pub fn renderTitle(
    part: *SidebarPart,
    rect: ui.Rect,
    palette: ?*const theme_colors_mod.ThemeColors,
) !void {
    const x = rect.x.snap();
    const y = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (!part.visible or width == 0 or height == 0 or !part.pane.has_title) return;

    const parent = part.base.getContainer() orelse return;
    const doc = parent.ownerDocument();
    const window = doc.defaultView() orelse return;
    const root = part.base.title_area orelse return;
    try root.setTestId(if (std.mem.eql(u8, part.pane.active_id orelse "", "scm")) "sidepanel.scm" else null);

    var hasher = std.hash.Wyhash.init(0);
    hashRect(&hasher, x, y, width, height);
    hashPalette(&hasher, palette);
    hashText(&hasher, part.pane.title_label.title);
    for ([_][]const pane.TitleAction{ part.pane.primary_actions.items, part.pane.secondary_actions.items }) |actions| {
        for (actions) |action| {
            hashText(&hasher, action.id);
            if (action.show_label) hashText(&hasher, action.label);
            hasher.update(&.{@intFromBool(action.show_label)});
            hasher.update(std.mem.asBytes(&@as(usize, action.label_max_width orelse 0)));
            if (action.icon) |icon| {
                hasher.update(if (palette) |icon_colors| icon_colors.icon(icon) else icon.fallback);
                hasher.update(&[_]u8{0});
            } else {
                hasher.update(std.mem.asBytes(&action.glyph));
            }
            hasher.update(&[_]u8{@intFromBool(action.enabled)});
        }
    }
    const signature = hasher.final();
    if (part.title_signature == signature) {
        try window.ensureLayout();
        return;
    }

    part.title_signature = null;
    part.title_nodes.clearRetainingCapacity();

    const colors = sidebarColors(palette);
    root.clearChildren();
    const bounds = part.base.bounds orelse ui.Rect{};
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatCast(rect.floatX() - bounds.floatX()) },
        .top = .{ .cells = @floatCast(rect.floatY() - bounds.floatY()) },
        .display = .flex,
        .flex_direction = .row,
        .align_items = .center,
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .background = colors.title_background,
        .color = colors.title_foreground,
    });

    const label = try doc.createElement(.span);
    const source_control = std.mem.eql(u8, part.pane.active_id orelse "", "scm");
    try label.setStyle(.{
        .padding = .{ .left = 1 },
        .min_width = .{ .cells = 0 },
        .overflow = .hidden,
        .white_space = .nowrap,
        .text_overflow = .ellipsis,
        .flex_grow = 1,
        .flex_basis = .{ .cells = 0 },
        .bold = source_control,
    });
    var title_buf: [96]u8 = undefined;
    _ = try label.appendText(if (source_control) part.pane.title_label.title else upperAscii(&title_buf, part.pane.title_label.title));
    _ = try root.appendChild(label);

    for ([_][]const pane.TitleAction{ part.pane.primary_actions.items, part.pane.secondary_actions.items }) |actions| {
        for (actions) |action| {
            const button = try view_pane.titleActionButton(doc, .button, action, palette, null);
            try button.setTabIndex(-1);
            try button.setAttribute("data-command", action.id);
            try button.setAttribute("aria-label", action.label);
            if (action.enabled) {
                var style = button.style();
                style.pointer = .pointer;
                try button.setStyle(style);
                try button.setHoverStyle(.{ .background = colors.hover_background });
                try button.addEventListener(.{ .context = part, .click = SidebarPart.onActionClick });
            }
            _ = try root.appendChild(button);
            try part.title_nodes.append(part.allocator, .{ .id = action.id, .node = button });
        }
    }

    const inset = try doc.createElement(.span);
    try inset.setStyle(.{ .width = .{ .cells = 1 }, .flex_shrink = 0 });
    _ = try root.appendChild(inset);

    try window.ensureLayout();
    part.title_signature = signature;
}

/// Paints the activity bar when it lives in the side bar: a one-row composite
/// bar of the visible view containers in the header (top) or footer (bottom).
pub fn renderCompositeBar(
    part: *SidebarPart,
    rect: ui.Rect,
    palette: ?*const theme_colors_mod.ThemeColors,
) !void {
    const x = rect.x.snap();
    const y = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (!part.visible or width == 0 or height == 0 or !part.pane.shouldShowCompositeBar()) return;

    const parent = part.base.getContainer() orelse return;
    const doc = parent.ownerDocument();
    const window = doc.defaultView() orelse return;

    var hasher = std.hash.Wyhash.init(0);
    hashRect(&hasher, x, y, width, height);
    hashPalette(&hasher, palette);
    hashText(&hasher, part.pane.active_id orelse "");
    for (part.pane.bar.items.items) |item| {
        hashText(&hasher, item.id);
        hasher.update(&[_]u8{@intFromBool(item.visible)});
        if (part.pane.getPaneComposite(item.id)) |descriptor| {
            if (descriptor.icon) |icon| {
                hasher.update(if (palette) |icon_colors| icon_colors.icon(icon) else icon.fallback);
                hasher.update(&[_]u8{0});
            }
        }
    }
    const signature = hasher.final();
    if (part.bar_signature == signature) {
        try window.ensureLayout();
        return;
    }

    part.bar_signature = null;
    part.bar_nodes.clearRetainingCapacity();

    const colors = sidebarColors(palette);
    const root = part.bar_element orelse blk: {
        const node = try doc.createElement(.div);
        _ = try parent.appendChild(node);
        try node.addEventListener(.{ .context = part, .mouse_down = SidebarPart.onTitleMouseDown });
        part.bar_element = node.retain();
        break :blk node;
    };
    const is_gui = doc.viewport.mode == .gui;
    const bar_pos = part.pane.getCompositeBarPosition();
    const bar_border_color = if (palette) |p| p.colorOr("activityBarTop.border", p.colorOr("sideBar.border", .{ .r = 43, .g = 43, .b = 43 })) else ui.Color{ .r = 43, .g = 43, .b = 43 };
    const bar_active_border = if (palette) |p| p.colorOr("activityBarTop.activeBorder", colors.bar_foreground) else colors.bar_foreground;
    root.clearChildren();
    const bounds = part.base.bounds orelse ui.Rect{};
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatCast(rect.floatX() - bounds.floatX()) },
        .top = .{ .cells = @floatCast(rect.floatY() - bounds.floatY()) },
        .display = .flex,
        .flex_direction = .row,
        .align_items = .center,
        .justify_content = .flex_start,
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .border = if (is_gui) (if (bar_pos == .bottom) .{ .top = 1 } else .{ .bottom = 1 }) else null,
        .border_style = if (is_gui) .single else null,
        .border_color = if (is_gui) bar_border_color else null,
        .overflow = .hidden,
        .background = colors.bar_background,
        .color = colors.bar_inactive_foreground,
    });

    for (part.pane.bar.items.items) |item| {
        if (!item.visible) continue;
        const descriptor = part.pane.getPaneComposite(item.id) orelse continue;
        const active = part.pane.active_id != null and std.mem.eql(u8, part.pane.active_id.?, item.id);
        const button = try doc.createElement(.button);
        button.setFocusable(true);
        try button.setTabIndex(-1);
        try button.setAttribute("aria-label", descriptor.name);
        try button.setAttribute("data-activity", item.id);
        try button.setAttribute("aria-pressed", if (active) "true" else "false");
        if (part.activity_bar) |bar| try activity_bar_mod.bindAction(bar, button);
        try button.setHoverStyle(.{ .color = colors.bar_foreground });
        try button.setStyle(.{
            .pointer = .pointer,
            .display = .flex,
            .align_items = .center,
            .justify_content = .center,
            .height = .{ .percent = 100 },
            .width = .{ .cells = 3 },
            .flex_shrink = 0,
            .border = if (is_gui and active) (if (bar_pos == .bottom) .{ .top = 2 } else .{ .bottom = 2 }) else null,
            .border_style = if (is_gui and active) .single else null,
            .border_color = if (is_gui and active) bar_active_border else null,
            .background = if (active) colors.bar_active_background else null,
            .color = if (active) colors.bar_foreground else colors.bar_inactive_foreground,
        });
        const icon_color = if (active) colors.bar_foreground else colors.bar_inactive_foreground;
        const glyph = if (descriptor.icon) |icon|
            (if (palette) |icon_colors| icon_colors.icon(icon) else icon.fallback)
        else
            "?";
        const svg_glyph = if (descriptor.icon) |icon|
            @import("../../../../platform/theme/common/iconPresentation.zig").codiconText(icon) orelse glyph
        else
            glyph;
        if (!try ui.Icon.appendSvg(button, svg_glyph, icon_color, 16)) {
            _ = try button.appendText(glyph);
        }
        const text = item.badge();
        if (text.len != 0) {
            const badge_node = try doc.createElement(.span);
            try badge_node.setStyle(.{ .color = colors.badge_foreground });
            _ = try badge_node.appendText(activity_bar_mod.badgeText(text, palette));
            _ = try button.appendChild(badge_node);
        }
        _ = try root.appendChild(button);
        try part.bar_nodes.append(part.allocator, .{ .id = item.id, .node = button });
    }

    try window.ensureLayout();
    part.bar_signature = signature;
}

/// Paints the side bar background and its title chrome (header composite bar,
/// title, footer composite bar). The active view renders into `contentRect`.
pub fn render(
    part: *SidebarPart,
    rect: ui.Rect,
    palette: ?*const theme_colors_mod.ThemeColors,
) !void {
    if (!part.visible) return;
    if (rect.w.snap() == 0 or rect.h.snap() == 0) return;
    const colors = sidebarColors(palette);
    if (part.base.parent) |parent| {
        var style = parent.style();
        style.background = colors.background;
        if (!std.meta.eql(style, parent.style())) try parent.setStyle(style);
    }
    const chrome = layout(part, rect);
    if (chrome.header == null and chrome.footer == null) {
        if (part.bar_element) |node| {
            node.remove();
            node.release();
            part.bar_element = null;
            part.bar_signature = null;
            part.bar_nodes.clearRetainingCapacity();
        }
    }
    if (chrome.header) |header| try renderCompositeBar(part, header, palette);
    if (part.pane.has_title) try renderTitle(part, chrome.title, palette);
    if (chrome.footer) |footer| try renderCompositeBar(part, footer, palette);
}

pub fn placeholderTitle(active_id: []const u8) []const u8 {
    if (std.mem.eql(u8, active_id, "scm")) return "Source Control is unavailable (no Git repository)";
    if (std.mem.eql(u8, active_id, "explorer") or std.mem.eql(u8, active_id, "search")) return "No folder is open";
    return "Nothing to show here";
}

pub fn renderDecorations(
    part: *SidebarPart,
    shown: bool,
    rect: ui.Rect,
    position: layout_service.Position,
    cell_borders: bool,
    glyph_frame: bool,
    highlighted: bool,
    hover: ui.Color,
    palette: ?*const theme_colors_mod.ThemeColors,
    drop_activity: ?ui.Rect,
) !void {
    const side = &part.base;
    try side.beginDecorations();
    defer side.endDecorations();
    if (!shown) return;
    const color = if (palette) |p| p.colorOr("sideBar.border", .{ .r = 70, .g = 70, .b = 70 }) else ui.Color{ .r = 70, .g = 70, .b = 70 };
    const bg = theme_colors_mod.windowBackground(palette);
    const is_gui = if (side.parent) |parent| parent.ownerDocument().viewport.mode == .gui else false;
    if (is_gui) {
        // Upstream VS Code draws a single 1px border on the inner edge facing
        // the editor (`sideBar.border` / `sash.hoverBorder`), not a 4-sided box.
        try side.decorate(rect, .{ .rule = .{
            .edge = if (position == .left) .right else .left,
            .color = if (highlighted) hover else color,
            .background = bg,
            .highlighted = highlighted,
            .preserve_text = true,
        } });
    } else {
        const framed = cell_borders or glyph_frame;
        if (framed) try side.decorate(rect, .{ .outline = .{ .color = color, .background = bg } });
        if (!framed or highlighted) try side.decorate(rect, .{ .rule = .{
            .edge = if (position == .left) .right else .left,
            .color = if (highlighted) hover else color,
            .background = bg,
            .highlighted = highlighted,
            .preserve_text = framed,
        } });
    }
    if (drop_activity) |drop_rect| {
        try side.decorate(drop_rect, @import("../views/viewPaneContainer.zig").ViewPaneContainer.dropDecoration(palette));
    }
}

/// Drag-and-drop and tests query the same DOM target as the listeners.
pub fn hitTest(part: *const SidebarPart, x: usize, y: usize) ?SidebarPart.Hit {
    if (!part.visible) return null;
    const parent = part.base.parent orelse return null;
    const window = parent.ownerDocument().defaultView() orelse return null;
    const target = (window.elementFromPoint(x, y) catch return null) orelse return null;
    for (part.bar_nodes.items) |entry| if (entry.node.contains(target)) return .{ .composite = entry.id };
    for (part.title_nodes.items) |entry| if (entry.node.contains(target)) return .{ .action = entry.id };
    return null;
}

pub fn compositeItemRect(part: *const SidebarPart, rect: ui.Rect, id: []const u8) ?ui.Rect {
    const chrome = layout(part, rect);
    const bar = chrome.header orelse chrome.footer orelse return null;
    if (part.bar_element == null) return null;
    for (part.bar_nodes.items) |entry| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        return ui.Rect.intersect(entry.node.boundingRect(), bar);
    }
    return null;
}

test "sidebarPart: width clamps to the terminal minimum" {
    var part = SidebarPart.init(std.testing.allocator, std.testing.io);
    defer part.deinit();

    try part.setWidth(4);
    try std.testing.expectEqual(@as(usize, 10), part.width);
    try part.setWidth(28);
    try std.testing.expectEqual(@as(usize, 28), part.width);
    try std.testing.expect(part.preferredWidth(0) == null);
}

test "sidebarPart: visibility, position and active pane composite" {
    var part = SidebarPart.init(std.testing.allocator, std.testing.io);
    defer part.deinit();

    try part.pane.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 1 });
    try part.pane.addPaneComposite(.{ .id = "search", .name = "Search", .order = 2 });

    try std.testing.expect(!part.visible);
    try std.testing.expect(try part.openPaneComposite("search"));
    try std.testing.expect(part.visible);
    try std.testing.expectEqualStrings("search", part.activePaneComposite().?.id);
    try std.testing.expectEqualStrings("Search", part.pane.title_label.title);

    try part.setPosition(.right);
    try std.testing.expectEqual(Position.right, part.position);
    try std.testing.expect(!try part.openPaneComposite("missing"));

    try part.hideActivePaneComposite();
    try std.testing.expect(!part.visible);
    try std.testing.expect(part.activePaneComposite() == null);
    try std.testing.expectEqualStrings("search", part.pane.last_active_id.?);
}

test "sidebarPart: activity bar position drives the composite bar" {
    var part = SidebarPart.init(std.testing.allocator, std.testing.io);
    defer part.deinit();
    try part.pane.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try part.pane.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1 });

    // Default: separate activity bar, no composite bar.
    try part.setLayoutSettings(.{ .activity_bar_location = .default });
    try std.testing.expect(!part.shouldShowCompositeBar());
    try std.testing.expect(part.shouldShowActivityBar());
    try std.testing.expectEqual(CompositeBarPosition.title, part.getCompositeBarPosition());
    try std.testing.expectEqual(@as(?CompositeBarPosition, null), part.pane.getCompositeBarPosition());

    // Top/bottom: the activity bar moves into the side bar composite bar.
    try part.setLayoutSettings(.{ .activity_bar_location = .top });
    try std.testing.expect(part.shouldShowCompositeBar());
    try std.testing.expect(!part.shouldShowActivityBar());
    try std.testing.expectEqual(CompositeBarPosition.top, part.getCompositeBarPosition());
    try std.testing.expectEqual(CompositeBarPosition.top, part.pane.getCompositeBarPosition().?);

    try part.setLayoutSettings(.{ .activity_bar_location = .bottom });
    try std.testing.expectEqual(CompositeBarPosition.bottom, part.pane.getCompositeBarPosition().?);

    // Hidden: no activity bar and no composite bar.
    try part.setLayoutSettings(.{ .activity_bar_location = .hidden });
    try std.testing.expect(!part.shouldShowCompositeBar());
    try std.testing.expect(!part.shouldShowActivityBar());
    try std.testing.expectEqual(@as(?CompositeBarPosition, null), part.pane.getCompositeBarPosition());

    // Auto-hide keeps the composite bar only while more than one container is
    // visible.
    try part.setLayoutSettings(.{ .activity_bar_location = .top, .activity_bar_auto_hide = true });
    try std.testing.expect(part.shouldShowCompositeBar());
    _ = try part.pane.setPaneCompositeVisible("search", false);
    try part.updateCompositeBar();
    try std.testing.expect(!part.shouldShowCompositeBar());
    try std.testing.expectEqual(@as(?CompositeBarPosition, null), part.pane.getCompositeBarPosition());
}

test "sidebarPart: title label, actions and hit testing" {
    const allocator = std.testing.allocator;

    var window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = SidebarPart.init(allocator, std.testing.io);
    defer part.deinit();
    try part.base.create(doc.root.?);
    try part.pane.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try part.pane.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1 });
    part.visible = true;
    _ = try part.pane.openPaneComposite("search", true);
    try part.pane.setTitleActions(&.{
        .{ .id = "search.action.clearSearchResults", .label = "Clear Search Results", .glyph = 'x' },
    }, &.{
        .{ .id = "workbench.action.search.toggleQueryDetails", .label = "Toggle Search Details", .glyph = 0x2026 },
    });

    const rect = ui.Rect.fromFloats(0, 0, 30, 3);
    try renderTitle(&part, layout(&part, rect).title, null);
    try window.paintFrame();

    const row = try window.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "SEARCH") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "x") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "\u{2026}") != null);

    const title = layout(&part, rect).title;
    // The actions are right-aligned with an inset at the frame edge.
    try std.testing.expectEqualStrings("search.action.clearSearchResults", hitTest(&part, 25, 0).?.action);
    try std.testing.expectEqualStrings("workbench.action.search.toggleQueryDetails", hitTest(&part, 28, 0).?.action);
    const edge = window.grid().index(29, 0);
    const background = window.grid().bg[edge];
    _ = try window.updateHoverAt(28, 0);
    try renderTitle(&part, title, null);
    try window.paintFrame();
    try std.testing.expect(hitTest(&part, 29, 0) == null);
    try std.testing.expectEqual(background, window.grid().bg[edge]);
    try std.testing.expect(window.grid().bg[window.grid().index(28, 0)] != background);
    try std.testing.expect(hitTest(&part, 2, 0) == null);
    try std.testing.expect(hitTest(&part, 2, 1) == null);
    try std.testing.expectEqual(@as(usize, 1), title.floatH());

    const narrow: ui.Rect = ui.Rect.fromFloats(0, 0, 12, 3);
    try renderTitle(&part, layout(&part, narrow).title, null);
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, '…'), window.grid().cluster[4]);
    for (5..8) |col| try std.testing.expectEqualStrings("search.action.clearSearchResults", hitTest(&part, col, 0).?.action);
    for (8..11) |col| try std.testing.expectEqualStrings("workbench.action.search.toggleQueryDetails", hitTest(&part, col, 0).?.action);
}

test "sidebarPart: composite bar header and footer layout" {
    const allocator = std.testing.allocator;

    var window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 3 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var activities = ActivityService.init(allocator);
    defer activities.deinit();
    var part = SidebarPart.init(allocator, std.testing.io);
    defer part.deinit();
    try part.bindActivities(&activities);
    try part.base.create(doc.root.?);
    try part.pane.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0, .icon = .{ .theme_icon = .{ .id = "files" }, .fallback = "E" } });
    try part.pane.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1, .icon = .{ .theme_icon = .{ .id = "search" }, .fallback = "F" } });
    part.visible = true;
    _ = try part.pane.openPaneComposite("search", true);
    try part.setLayoutSettings(.{ .activity_bar_location = .top });

    const rect = ui.Rect.fromFloats(0, 0, 30, 3);
    const chrome = layout(&part, rect);
    try std.testing.expectEqual(@as(usize, 0), ui.cell.snap(chrome.header.?.y));
    try std.testing.expectEqual(@as(usize, 1), chrome.title.y.snap());
    try std.testing.expectEqual(@as(usize, 2), chrome.content.y.snap());
    try std.testing.expect(chrome.footer == null);

    try renderCompositeBar(&part, chrome.header.?, null);
    try window.paintFrame();
    try renderTitle(&part, chrome.title, null);
    try window.paintFrame();
    const bar_row = try window.grid().rowText(allocator, 0);
    defer allocator.free(bar_row);
    try std.testing.expectEqual(@as(u8, 'E'), bar_row[1]);
    try std.testing.expectEqual(@as(u8, 'F'), bar_row[4]);
    try std.testing.expectEqual(ui.cell.packColor(sidebarColors(null).bar_inactive_foreground), window.grid().fg[1]);
    try std.testing.expectEqual(ui.cell.packColor(sidebarColors(null).bar_foreground), window.grid().fg[4]);
    try std.testing.expectEqual(window.grid().bg[1], window.grid().bg[4]);
    try std.testing.expectEqual(@as(u16, 0), window.grid().attrs[4] & ui.cell.Attr.underline);
    try std.testing.expectEqualStrings("explorer", hitTest(&part, 1, 0).?.composite);
    try std.testing.expectEqualStrings("search", hitTest(&part, 4, 0).?.composite);
    try std.testing.expect(hitTest(&part, 1, 1) == null);

    // A container badge takes a cell inside the item, like the activity rail.
    try activities.showViewContainerActivity("search", .{ .id = "results", .badge = .{ .description = "4" } });
    try renderCompositeBar(&part, chrome.header.?, null);
    try window.paintFrame();
    const badge_row = try window.grid().rowText(allocator, 0);
    defer allocator.free(badge_row);
    try std.testing.expect(std.mem.indexOf(u8, badge_row, "⁴") != null);

    // The bottom position moves the bar into the footer and keeps the title on
    // top.
    try part.setLayoutSettings(.{ .activity_bar_location = .bottom });
    const bottom = layout(&part, rect);
    try std.testing.expect(bottom.header == null);
    try std.testing.expectEqual(@as(usize, 0), bottom.title.y.snap());
    try std.testing.expectEqual(@as(usize, 1), bottom.content.y.snap());
    try std.testing.expectEqual(@as(usize, 2), ui.cell.snap(bottom.footer.?.y));
    try std.testing.expectEqual(@as(usize, 1), bottom.content.h.snap());
    _ = try part.pane.openPaneComposite("explorer", true);
    activities.removeActivity("search", "results");
    try renderCompositeBar(&part, bottom.footer.?, null);
    try window.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(sidebarColors(null).bar_foreground), window.grid().fg[window.grid().index(1, 2)]);
    try std.testing.expectEqual(ui.cell.packColor(sidebarColors(null).bar_inactive_foreground), window.grid().fg[window.grid().index(4, 2)]);
    try std.testing.expectEqual(@as(u16, 0), window.grid().attrs[window.grid().index(1, 2)] & ui.cell.Attr.underline);
}

test "sidebarPart: switching views follows the visible bar order" {
    const allocator = std.testing.allocator;
    var part = SidebarPart.init(allocator, std.testing.io);
    defer part.deinit();
    try part.pane.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try part.pane.addPaneComposite(.{ .id = "search", .name = "Search", .order = 1 });
    try part.pane.addPaneComposite(.{ .id = "scm", .name = "Source Control", .order = 2 });
    _ = try part.pane.openPaneComposite("search", true);
    try part.setLayoutSettings(.{ .activity_bar_location = .top });

    try std.testing.expectEqualStrings("scm", (try part.switchViewTarget(1, allocator)).?);
    try std.testing.expectEqualStrings("explorer", (try part.switchViewTarget(-1, allocator)).?);

    // With the separate activity bar the ids come from the rail.
    try part.setLayoutSettings(.{ .activity_bar_location = .default });
    var bar = activity_bar_mod.ActivityBarPart.init(allocator);
    defer bar.deinit();
    try bar.addActivity(.{ .id = "explorer", .name = "Explorer", .order = 0 });
    try bar.addActivity(.{ .id = "search", .name = "Search", .order = 1 });
    part.attachActivityBar(&bar);
    try std.testing.expectEqualStrings("explorer", (try part.switchViewTarget(1, allocator)).?);
}

const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const Menu = context_menus.Menu;
const MenuAnchor = context_menus.Anchor;
const MenuService = @import("../../../../platform/actions/common/menuService.zig").MenuService;
const ContextKeys = @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService;
const CommandRegistry = @import("../../commands.zig").CommandRegistry;
const ViewDescriptorService = @import("../../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService;

pub const ViewMenuSource = enum { header, container, overflow };

/// Terminal context view adapter for the ViewPaneContainer/PaneCompositePart
/// menu actions. Commands use the invoking button or view header as anchor.
pub const SidebarViewMenus = struct {
    allocator: Allocator,
    sidebar: *SidebarPart,
    descriptors: *ViewDescriptorService,
    context_menu: context_menus.IContextMenuService,
    menus: *MenuService,
    context_keys: *const ContextKeys,
    commands: *CommandRegistry,
    action_anchor: ?MenuAnchor = null,

    pub fn runTitleAction(self: *SidebarViewMenus, id: []const u8, anchor: ?MenuAnchor) void {
        const previous = self.action_anchor;
        defer self.action_anchor = previous;
        self.action_anchor = anchor;
        self.commands.execute(id) catch {};
    }

    fn menuAnchor(self: *SidebarViewMenus, id: []const u8) MenuAnchor {
        if (self.action_anchor) |anchor| return anchor;
        if (self.sidebar.pane.active_id) |active| {
            if (self.sidebar.getViewPaneContainer(active)) |container| {
                if (container.titleActionRect(id)) |rect| return .{ .x = rect.x.snap(), .y = rect.bottom().snap() };
            }
        }
        const rect = if (self.sidebar.base.title_area) |title| title.boundingRect() else ui.Rect{};
        return .{ .x = rect.right().snap() -| 1, .y = rect.bottom().snap() };
    }

    const ActionContext = struct {
        service: *SidebarViewMenus,
        container_id: []const u8 = "",
        view_id: ?[]const u8 = null,
    };

    fn otherContainer(self: *SidebarViewMenus, container: *ViewPaneContainer) ?*ViewPaneContainer {
        var it = self.sidebar.view_pane_containers.valueIterator();
        while (it.next()) |candidate| {
            if (candidate.container != container) return candidate.container;
        }
        return null;
    }

    pub fn showContainerMenu(self: *SidebarViewMenus, container_id: []const u8, action_id: []const u8) !void {
        const container = self.sidebar.getViewPaneContainer(container_id) orelse return;
        try self.show(container, .overflow, null, self.menuAnchor(action_id));
    }

    pub fn showSecondaryMenu(self: *SidebarViewMenus, view_id: []const u8, action_id: []const u8) !void {
        const model = self.descriptors.getViewContainerByViewId(view_id) orelse return;
        const container = self.sidebar.getViewPaneContainer(model.container.id) orelse return;
        const menu = try Menu.init(self.allocator, ActionContext{ .service = self }, runAction);
        errdefer menu.deinit();
        try container.appendSecondaryActions(view_id, menu, self.menus, self.context_keys.getContext());
        try self.context_menu.showContextMenu(menu, self.menuAnchor(action_id));
    }

    pub fn show(self: *SidebarViewMenus, container: *ViewPaneContainer, source: ViewMenuSource, header_id: ?[]const u8, anchor: MenuAnchor) !void {
        const model = container.model;
        const menu = try Menu.init(self.allocator, ActionContext{ .service = self }, runAction);
        errdefer menu.deinit();
        const arena = menu.arena.allocator();
        const action = menu.getActionsContext(ActionContext).?;
        action.container_id = try arena.dupe(u8, model.container.id);
        const visible = try model.visibleViews(arena);
        const selected_id = header_id orelse if (visible.len == 1 and source != .overflow) visible[0].id else null;
        if (selected_id) |id| {
            for (visible) |view| {
                if (!std.mem.eql(u8, view.id, id)) continue;
                action.view_id = try arena.dupe(u8, view.id);
                const other = self.otherContainer(container);
                if (other != null and model.canMoveTo(view.id, other.?.model)) {
                    try menu.add("moveView", .{ .label = try std.fmt.allocPrint(arena, "Move View to {s}", .{other.?.model.container.title}) });
                }
                if (source == .header) {
                    try menu.add("hideView", .{
                        .label = try std.fmt.allocPrint(arena, "Hide '{s}'", .{view.name}),
                        .enabled = view.can_toggle_visibility and visible.len > 1,
                    });
                }
                if (menu.items.items.len != 0) try menu.separator();
                break;
            }
        }
        for (model.views.items) |view| {
            if (!view.in_container or !view.available) continue;
            try menu.add(try arena.dupe(u8, view.id), .{
                .label = view.name,
                .type = .checkbox,
                .checked = view.visible,
                .enabled = view.can_toggle_visibility and (!view.visible or visible.len > 1),
            });
        }
        if (source == .overflow) {
            // PaneComposite.getSecondaryActions flattens Views when it is
            // the only group, and combines it with a merged pane's actions.
            const has_enabled = for (menu.items.items) |item| {
                if (item.enabled) break true;
            } else false;
            if (!has_enabled) menu.items.clearRetainingCapacity();
            if (visible.len == 1 and container.merge_view_with_container_when_single_view) {
                const view_actions = menu.items;
                menu.items = .empty;
                try container.appendSecondaryActions(visible[0].id, menu, self.menus, self.context_keys.getContext());
                if (menu.items.items.len == 0) {
                    menu.items = view_actions;
                } else if (view_actions.items.len > 0) {
                    try menu.items.insertSlice(arena, 0, &.{
                        .{ .type = .submenu, .label = "Views", .submenu = view_actions.items },
                        .{ .type = .separator },
                    });
                }
            }
        }
        try self.context_menu.showContextMenu(menu, anchor);
    }

    fn runAction(action: *ActionContext, id: []const u8) !void {
        const self = action.service;
        const container = self.sidebar.getViewPaneContainer(action.container_id) orelse return self.commands.execute(id);
        if (std.mem.eql(u8, id, "moveView")) {
            if (self.otherContainer(container)) |destination| {
                const view_id = action.view_id orelse return;
                if (self.descriptors.moveViewsToContainer(&.{view_id}, destination.model)) try self.sidebar.openMovedView(destination, view_id);
            }
            return;
        }
        if (std.mem.eql(u8, id, "hideView")) {
            if (container.model.isVisible(action.view_id.?)) container.model.toggleVisibility(action.view_id.?);
        } else if (container.model.contains(id)) {
            container.model.toggleVisibility(id);
        } else return self.commands.execute(id);
    }
};

pub const sidebar_view_menus_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(SidebarViewMenus, "sidebarViewMenus");

const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

pub fn viewMenuAction(comptime id: []const u8, title: []const u8, comptime view_id: []const u8) Action2 {
    return .{
        .command = .{ .id = id, .title = title },
        .f1 = false,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor) !void {
                const service = try accessor.get(sidebar_view_menus_id);
                try service.showSecondaryMenu(view_id, id);
            }
        }.run,
    };
}

pub fn containerMenuAction(comptime id: []const u8, title: []const u8, comptime container_id: []const u8) Action2 {
    return .{
        .command = .{ .id = id, .title = title },
        .f1 = false,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor) !void {
                const service = try accessor.get(sidebar_view_menus_id);
                try service.showContainerMenu(container_id, id);
            }
        }.run,
    };
}
