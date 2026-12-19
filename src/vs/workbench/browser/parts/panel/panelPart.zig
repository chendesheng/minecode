// Port of the portable state in
// `src/vs/workbench/browser/parts/panel/panelPart.ts`, plus the terminal
// panel title view.
//
// The browser part inherits `AbstractPaneCompositePart`, hosts the panel title
// composite bar (Terminal, Problems, Output, Debug Console, Ports) and moves
// the panel between `Position.BOTTOM/TOP/LEFT/RIGHT`. The terminal model keeps
// the pane composites, the visible/size/position state and the active
// container; the same file paints the composite bar and routes its hit
// testing, matching `activitybarPart.zig`.
//
// The title bar uses window pointer capture for the browser composite
// drag observer, including releases outside the title and capture loss.
// Terminal adaptation: the panel uses the same four positions in the cell
// grid; the title is one cell row. The title
// is still built the upstream way: `renderTitle` creates a `ui.Document`
// element tree (flex row, one element per composite) and paints it through a
// `ui.Window`, so tabs keep DOM-shaped node state instead of ad-hoc spans.
// Like upstream, the default is text labels; icon-only mode resolves container
// icons through the terminal presentation. The active tab's browser
// `panelTitle.activeBorder` line is painted as a one-cell cell-border top
// stroke when the terminal supports cell borders; without that support the
// active/inactive foregrounds remain the only indicator.
//
// Composite tabs are draggable and reorderable like `CompositeBar` /
// `CompositeDragAndDrop`: a press arms a `ui.DragSession`, a three-cell move
// starts the drag, the upstream left/right 40%/50% target rule paints the
// `panel.dropBorder` insertion line, an 800 ms hover activates the target tab,
// and the drop pins/moves the item and saves `workbench.panel.pinnedPanels` to
// profile storage. Cross-location/view drags and the overflow switcher remain
// unported; the browser drag ghost is an element snapshot owned by the UI
// drag session.
//
// PanelTitle menu actions are resolved through MenuService and reserve the
// trailing title cells. Floating panels and the overflow switcher are not
// ported.

const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const Allocator = std.mem.Allocator;
const pane = @import("../paneCompositePart.zig");
const layout_mod = @import("../../layout.zig");
const theme_colors_mod = @import("../../themeColors.zig");
const ui = @import("ui");
const menus = @import("../../../../platform/actions/common/menuService.zig");
const IAction = @import("../../../../base/common/actions.zig").IAction;
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const window_mod = @import("../../../../base/common/windowDispatch.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");

pub const Position = layout_mod.Position;

const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
const Part = @import("../../part.zig").Part;
const ViewPaneContainer = @import("../views/viewPaneContainer.zig").ViewPaneContainer;
const config_keys = @import("../../../../platform/configuration/common/configuration.zig");
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

/// Upstream `pinnedViewContainersKey` for the panel part.
pub const pinned_containers_key = "workbench.panel.pinnedPanels";
/// Upstream `DelayedDragHandler` timeout for drag-over activation.
const drag_activation_delay_ms: i64 = 800;
/// Upstream insertion line is 2 px of a 24 px strip; one cell of CSS border is
/// 16/256 cell and the editor tabs use 6/256 for the same 1 px line.
const indicator_stroke_cells: f64 = 6;

const DragSource = struct { id: []const u8 };
pub const DragTarget = struct { id: []const u8, before: bool };
const CompositeDrag = ui.DragSession(DragSource, DragTarget, void);

const StoredPinnedItem = struct {
    id: []const u8,
    pinned: bool = true,
    visible: bool = true,
    order: usize = 0,
};

pub const PanelPart = struct {
    base: Part,
    allocator: Allocator,
    pane: pane.PaneCompositePart,
    visible: bool = false,
    focused: bool = false,
    layout_service: ?*layout_mod.Layout = null,
    palette: ?*const ?*theme_colors_mod.ThemeColors = null,
    rendering: bool = false,
    render_again: bool = false,
    show_labels: bool = true,
    composite_bar: @import("../paneCompositeBar.zig").PaneCompositeBar = .{},
    view_pane_containers: std.StringHashMapUnmanaged(ContainerRegistration) = .empty,
    /// Terminal cells. Upstream stores pixels in the layout service.
    size: usize = 10,
    position: Position = .bottom,
    minimum_width: usize = @import("../../../services/layout/browser/layoutService.zig").widthInCells(300),
    /// Upstream `minimumHeight` is 77 px; the terminal title plus one content
    /// row is the smallest useful panel.
    minimum_height: usize = 2,
    maximum_height: usize = std.math.maxInt(usize),
    panes: ?@import("../../../services/panecomposite/browser/panecomposite.zig").IPaneCompositePartService = null,
    /// Composite-bar hover, including nested label and badge elements.
    hovered_id: ?[]const u8 = null,
    /// Title elements used for hit testing in the window document.
    title_nodes: std.array_list.Managed(TitleNode),
    title_action_nodes: std.array_list.Managed(TitleNode),
    menu_service: ?*menus.MenuService = null,
    context_keys: ?*const @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService = null,
    title_menu: ?*menus.Menu = null,
    view_title_menus: std.StringHashMapUnmanaged(*menus.Menu) = .empty,
    /// Inputs used to build the current title elements.
    title_signature: ?u64 = null,
    /// Profile storage for the pinned composite order (upstream
    /// `PaneCompositeBar.pinnedViewContainersKey`).
    storage: ?storage_mod.IStorageService = null,
    /// Window deadline used by the upstream 800 ms drag-over activation.
    activation_task: window_mod.Task = .{},
    drag_pointer: ?*ui.Pointer = null,
    /// Tab drag session and the current insert target. The session owns the
    /// cell drag image; the part owns the target/insertion feedback.
    drag: CompositeDrag = .{},
    drag_target: ?DragTarget = null,
    drag_overlay_window: ?*ui.Window = null,
    drag_overlay: ?ui.Window.OverlayRegistration = null,
    /// The tab pressed by the current mouse gesture (activation on release,
    /// like the browser action bar's click).
    pressed_tab: ?[]const u8 = null,
    /// The title row rect from the last paint; drag targets use the same
    /// coordinates as the tab boxes (the panel frame may be inset by a border).
    title_rect: ?ui.Rect = null,

    const ContainerRegistration = pane.ContainerRegistration;

    pub const TitleNode = struct {
        id: []const u8,
        node: *ui.Node,
    };

    pub fn init(allocator: Allocator) PanelPart {
        var part = PanelPart{
            .base = Part.init(allocator, .panel, PanelPart),
            .allocator = allocator,
            .pane = pane.PaneCompositePart.init(
                allocator,
                "workbench.contributions.panels",
                "workbench.parts.panel",
                .panel,
            ),
            .title_nodes = std.array_list.Managed(TitleNode).init(allocator),
            .title_action_nodes = std.array_list.Managed(TitleNode).init(allocator),
        };
        // PanelPart always shows its composite bar in the title.
        part.pane.composite_bar_position = .title;
        part.base.create_title_area = createTitleArea;
        part.base.create_content_area = createContentArea;
        part.base.layout_contents = layoutContents;
        part.base.resize_primary = resizePrimary;
        part.base.apply_position = applyPosition;
        return part;
    }

    fn createTitleArea(base: *Part, parent: *ui.Node) !*ui.Node {
        const self: *PanelPart = @fieldParentPtr("base", base);
        const node = try parent.appendChild(try parent.ownerDocument().createElement(.div));
        try node.addEventListener(.{
            .context = self,
            .mouse_down = onTitleMouse,
            .mouse_up = onTitleMouse,
            .mouse_move = onTitleMouse,
            .mouse_leave = onTitleLeave,
            .key_down = onTitleKey,
        });
        // AbstractPaneCompositePart.createTitleArea creates the global
        // toolbar. A composite contributes its own actions when opened.
        if (self.menu_service) |service| {
            const keys = self.context_keys orelse return error.MissingContextKeyService;
            try self.attachTitleMenu(service, keys.getContext());
            if (self.pane.active_id) |id| try self.createViewTitleMenu(id);
        }
        return node.retain();
    }

    const TitleTarget = struct {
        items: []const TitleNode,
        index: usize,
        action: bool,

        fn id(self: TitleTarget) []const u8 {
            return self.items[self.index].id;
        }
    };

    fn titleTarget(self: *const PanelPart, target: ?*ui.Node) ?TitleTarget {
        const node = target orelse return null;
        for ([_][]const TitleNode{ self.title_nodes.items, self.title_action_nodes.items }, 0..) |items, bar| {
            for (items, 0..) |item, index| {
                if (item.node.contains(node)) return .{ .items = items, .index = index, .action = bar == 1 };
            }
        }
        return null;
    }

    fn titleTargetAt(self: *const PanelPart, x: usize, y: usize) ?TitleTarget {
        if (!self.visible) return null;
        const title = self.base.title_area orelse return null;
        const window = title.ownerDocument().defaultView() orelse return null;
        return self.titleTarget(window.elementFromPoint(x, y) catch return null);
    }

    fn activateTitle(self: *PanelPart, target: TitleTarget) void {
        if (target.action) {
            self.runTitleAction(target.id()) catch {};
        } else if (self.panes) |panes| {
            _ = panes.openPaneComposite(target.id(), .panel, true) catch false;
        }
    }

    fn onTitleLeave(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *PanelPart = @ptrCast(@alignCast(context.?));
        self.setHovered(null);
    }

    fn onTitleMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *PanelPart = @ptrCast(@alignCast(context.?));
        const target = self.titleTarget(event.target);
        if (event.kind == .move) {
            self.setHovered(if (target) |item| item.id() else null);
            return;
        }
        if (event.button != .left) return;
        if (event.kind == .up and (target == null or target.?.action)) self.cancelPressedTab();
        const item = target orelse return;
        event.preventDefault();
        event.stopPropagation();
        if (event.kind == .down) {
            if (item.action) {
                self.activateTitle(item);
            } else {
                // The drag session can outlive the label that received the press.
                var sample = event.*;
                sample.target = null;
                sample.current_target = null;
                self.pressTitleTab(item.id(), &sample);
            }
        } else if (!item.action and self.releaseTitleTab(item.id())) {
            self.activateTitle(item);
        }
    }

    // Horizontal ActionBar navigation. Terminal key-down also supplies the
    // Enter/Space activation normally delivered by the browser on key-up.
    fn onTitleKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.mods.ctrl or event.mods.alt or event.mods.shift) return;
        const self: *PanelPart = @ptrCast(@alignCast(context.?));
        const item = self.titleTarget(event.target) orelse return;
        const index: ?usize = switch (event.key) {
            .left => if (item.index == 0) item.items.len - 1 else item.index - 1,
            .right => (item.index + 1) % item.items.len,
            .home => 0,
            .end => item.items.len - 1,
            .enter => null,
            .char => |ch| if (ch == ' ') null else return,
            else => return,
        };
        event.preventDefault();
        event.stopPropagation();
        if (index) |next| {
            _ = item.items[next].node.focus();
        } else {
            item.items[item.index].node.blur();
            self.activateTitle(item);
        }
    }

    fn createContentArea(base: *Part, parent: *ui.Node) !*ui.Node {
        const self: *PanelPart = @fieldParentPtr("base", base);
        const content = try self.pane.createContentArea(parent);
        try content.addEventListener(.{ .context = self, .capture = true, .mouse_down = onContentPress });
        return content;
    }

    // Terminal focus adaptation for AbstractPaneCompositePart's focus tracker.
    // Give the panel focus before an inner control chooses a more specific target.
    fn onContentPress(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *PanelPart = @ptrCast(@alignCast(context.?));
        if (self.pane.activeBody()) |body| if (body.handles_pointer_focus) return;
        if (self.layout_service) |manager| manager.interface().focusPart(.panel);
    }

    pub fn deinit(self: *PanelPart) void {
        self.cancelDrag();
        self.activation_task.schedule(null);
        var registrations = self.view_pane_containers.valueIterator();
        while (registrations.next()) |entry| entry.dispose();
        self.view_pane_containers.deinit(self.allocator);
        self.composite_bar.deinit(self.allocator);
        self.base.deinit();
        if (self.base.title_area) |node| {
            node.remove();
            node.release();
        }
        self.base.title_area = null;
        self.title_nodes.deinit();
        self.title_action_nodes.deinit();
        if (self.title_menu) |menu| {
            menu.deinit();
            self.allocator.destroy(menu);
        }
        var view_menus = self.view_title_menus.valueIterator();
        while (view_menus.next()) |menu| {
            menu.*.deinit();
            self.allocator.destroy(menu.*);
        }
        self.view_title_menus.deinit(self.allocator);
        self.pane.deinit();
    }

    /// AbstractPaneCompositePart's title toolbar resolves its menu through
    /// MenuService and refreshes on the menu/context-key event.
    fn attachTitleMenu(self: *PanelPart, service: *menus.MenuService, context: @import("../../../../platform/contextkey/common/contextkey.zig").IContext) !void {
        if (self.title_menu != null) return;
        const menu = try service.createMenu(self.allocator, @import("../../../../platform/actions/common/actions.zig").menu_ids.PanelTitle, context);
        errdefer {
            menu.deinit();
            self.allocator.destroy(menu);
        }
        _ = try menu.onDidChange.listenSignal(self, onTitleMenuChanged);
        self.title_menu = menu;
        errdefer self.title_menu = null;
        try self.onTitleMenuChanged();
    }

    /// ViewPaneContainer merges a sole active pane's title toolbar with
    /// the composite toolbar. The registered menu ID belongs to that view.
    fn createViewTitleMenu(self: *PanelPart, view_id: []const u8) !void {
        if (self.title_menu == null or self.view_title_menus.contains(view_id)) return;
        const body = self.pane.bodies.get(view_id) orelse return;
        const menu_id = body.title_menu_id orelse return;
        const service = self.menu_service orelse return;
        const keys = self.context_keys orelse return error.MissingContextKeyService;
        const context = keys.getContext();
        const menu = try service.createMenu(self.allocator, menu_id, context);
        errdefer {
            menu.deinit();
            self.allocator.destroy(menu);
        }
        _ = try menu.onDidChange.listenSignal(self, onTitleMenuChanged);
        try self.view_title_menus.put(self.allocator, view_id, menu);
        errdefer _ = self.view_title_menus.remove(view_id);
        try self.onTitleMenuChanged();
    }

    fn onTitleMenuChanged(self: *PanelPart) !void {
        // Keep the current action nodes attached until the next title render.
        // Context changes can invalidate the menu after the title was rendered
        // in this frame; clearing the hit-test metadata immediately would leave
        // the rendered buttons unclickable for that frame. The render loop
        // clears and rebuilds the nodes after `title_signature` invalidation.
        self.title_signature = null;
        try self.base.fireChange();
    }

    fn navigationActions(menu: ?*menus.Menu) []const IAction {
        for ((menu orelse return &.{}).getActions()) |group| {
            if (std.mem.eql(u8, group.id, "navigation")) return group.actions;
        }
        return &.{};
    }

    fn titleActionGroups(self: *const PanelPart) [2][]const IAction {
        const view_menu = if (self.pane.active_id) |id| self.view_title_menus.get(id) else null;
        return .{ navigationActions(view_menu), navigationActions(self.title_menu) };
    }

    pub fn titleActionTooltip(self: *const PanelPart, id: []const u8) ?[]const u8 {
        for (self.titleActionGroups()) |group| for (group) |action| {
            if (std.mem.eql(u8, action.id(), id)) return if (action.tooltip().len != 0) action.tooltip() else action.label();
        };
        return null;
    }

    pub fn runTitleAction(self: *PanelPart, id: []const u8) !void {
        for (self.titleActionGroups()) |group| for (group) |action| {
            if (!std.mem.eql(u8, action.id(), id)) continue;
            if (action.enabled()) try action.execute(null);
            return;
        };
    }

    /// ViewPaneContainers registered by contributions to the panel use the
    /// same visibility and focus lifecycle as sidebar containers.
    pub fn registerViewPaneContainer(self: *PanelPart, container: *ViewPaneContainer, hide_if_empty: bool) !void {
        const binding = try ContainerRegistration.init(&self.pane, container, self, onTitleMenuChanged);
        errdefer binding.dispose();
        try self.view_pane_containers.putNoClobber(self.allocator, container.model.container.id, binding);
        errdefer _ = self.view_pane_containers.remove(container.model.container.id);
        try self.pane.registerViewPaneContainer(container);
        errdefer self.pane.unregisterBody(container.model.container.id);
        container.setVisible(self.visible and self.pane.active_id != null and std.mem.eql(u8, self.pane.active_id.?, container.model.container.id));
        if (hide_if_empty) try self.composite_bar.onDidRegisterViewContainer(&self.pane, container.model);
        errdefer self.composite_bar.onDidDeregisterViewContainer(container.model.container.id);
        try self.onTitleMenuChanged();
    }

    pub fn unregisterViewPaneContainer(self: *PanelPart, container: *ViewPaneContainer) void {
        self.composite_bar.onDidDeregisterViewContainer(container.model.container.id);
        self.pane.unregisterBody(container.model.container.id);
        container.setVisible(false);
        container.setFocused(false);
        if (self.view_pane_containers.fetchRemove(container.model.container.id)) |entry| entry.value.dispose();
        self.onTitleMenuChanged() catch {};
    }

    pub fn getViewPaneContainer(self: *const PanelPart, id: []const u8) ?*ViewPaneContainer {
        return if (self.view_pane_containers.get(id)) |entry| entry.container else null;
    }

    pub fn activeViewPaneContainer(self: *const PanelPart) ?*ViewPaneContainer {
        return self.getViewPaneContainer(self.pane.active_id orelse return null);
    }

    pub fn bindConfiguration(self: *PanelPart, binding: config_keys.IConfigurationService, workspace: *const WorkspaceContextService) !void {
        const key = @import("../../../services/layout/browser/layoutService.zig").LayoutSettings.panel_show_labels;
        try self.base.bindSettings(binding, workspace, PanelPart, &.{key}, struct {
            fn apply(part: *PanelPart, config: anytype, root: ?[]const u8) !void {
                const value = config.getValueWithOverrides(key, .{ .resource = root });
                try part.setShowLabels(if (value != null and value.?.* == .bool) value.?.bool else true);
            }
        }.apply);
    }

    pub fn setShowLabels(self: *PanelPart, show_labels: bool) !void {
        if (self.show_labels == show_labels) return;
        self.show_labels = show_labels;
        self.title_signature = null;
        try self.base.fireChange();
    }

    fn bindActivities(self: *PanelPart, service: *ActivityService) !void {
        try self.pane.bar.bindActivities(.{ .service = service, .context = self, .changed = onActivityChanged });
    }

    fn onActivityChanged(context: *anyopaque) void {
        const self: *PanelPart = @ptrCast(@alignCast(context));
        self.title_signature = null;
        self.requestRender();
    }

    pub fn attachPresentation(self: *PanelPart, window: *ui.Window, activity_service: *ActivityService, services: anytype) !void {
        try self.bindActivities(activity_service);
        _ = try self.pane.on_did_change.listenSignal(self, onTitleMenuChanged);
        self.layout_service = services.layout_service;
        self.palette = services.palette;
        self.menu_service = services.menu_service;
        self.context_keys = services.context_keys;
        self.base.ui_window = window;
        self.requestRender();
    }

    fn layoutContents(base: *Part) void {
        const self: *PanelPart = @fieldParentPtr("base", base);
        const manager = self.layout_service orelse return;
        const geom = manager.terminal_geometry orelse return;
        self.pane.layoutComposite(base, if (geom.panelShown()) self.compositeLayout(geom.panelRect(), (self.palette orelse return).*) else null, null);
        self.requestRender();
    }

    fn compositeLayout(self: *PanelPart, rect: ui.Rect, palette: ?*const theme_colors_mod.ThemeColors) pane.CompositeLayout {
        return .{
            .content = contentRect(rect),
            .title = .{
                .rect = rect,
                .end = titleContentEnd(self, rect),
                .actions_start = titleActionsStart(self, rect),
            },
            .focused = if (self.pane.focused_id != null) self.pane.activeCompositeFocused() else self.focused,
            .palette = palette,
        };
    }

    fn renderNow(self: *PanelPart) void {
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

    pub fn renderForPresentation(self: *PanelPart) void {
        self.renderNow();
    }

    fn requestRender(self: *PanelPart) void {
        if (self.base.ui_window) |window| window.requestPresentation();
    }

    fn renderOnce(self: *PanelPart) !void {
        if (self.base.parent == null) return;
        const manager = self.layout_service orelse return;
        const geom = manager.terminal_geometry orelse return;
        const palette = (self.palette orelse return).*;
        const shown = geom.panelShown();
        if (!shown) {
            self.pane.layoutComposite(&self.base, null, null);
        }
        if (shown) {
            const rect = geom.panelRect();
            const toolbar_width = self.pane.activeToolbarWidth(rect);
            try renderTitle(self, rect, self.pane.focused_id != null or self.focused, palette, toolbar_width);
            try manager.layoutSashes(toolbar_width);
            _ = try self.pane.layoutActiveComposite(self.compositeLayout(rect, palette));
        }
        const frame = geom.panelFrameRect();
        const sash_css = @import("../../../../base/browser/ui/sash/sash_css.zig");
        try renderDecorations(
            self,
            shown,
            frame,
            manager.getPanelPosition(),
            geom.part.cell_borders,
            geom.glyphPanelFrame(frame),
            manager.isSashHighlighted(.panel),
            sash_css.hoverStyle(if (palette) |colors| colors.sashHoverBorder() else null).background.?,
            palette,
        );
    }

    pub fn hasCompositeFocus(self: *const PanelPart, id: []const u8) bool {
        return self.visible and self.pane.activeCompositeFocused() and std.mem.eql(u8, self.pane.active_id.?, id);
    }

    pub fn setFocused(self: *PanelPart, focused: bool) void {
        self.focused = focused;
        self.pane.setBodyFocused(focused and self.visible);
        if (self.activeViewPaneContainer()) |container| container.setFocused(focused and self.visible);
        if (focused and self.visible) {
            const panel = self.base.getContainer() orelse return;
            if (!panel.contains(panel.ownerDocument().focusedElement())) self.pane.focusBody();
        }
        self.requestRender();
    }

    pub fn setVisible(self: *PanelPart, visible: bool) !void {
        if (self.visible == visible) return;
        if (!visible) self.cancelDrag();
        self.visible = visible;
        try self.pane.setVisible(visible);
        self.pane.setBodyFocused(self.focused and visible and self.pane.activeCompositeFocused());
        self.pane.setBodyVisible(visible);
        if (self.activeViewPaneContainer()) |container| {
            container.setVisible(visible);
            container.setFocused(self.focused and visible);
        }
        try self.base.setVisible(visible);
        try self.base.fireChange();
    }

    pub fn isVisible(self: *const PanelPart) bool {
        return self.visible;
    }

    pub fn resizePrimary(base: *Part, size: usize) !usize {
        const self: *PanelPart = @fieldParentPtr("base", base);
        try self.setSize(size);
        return self.size;
    }

    pub fn setSize(self: *PanelPart, size: usize) !void {
        const horizontal = @import("../../../services/layout/browser/layoutService.zig").isHorizontal(self.position);
        const clamped = if (horizontal) @max(self.minimum_height, @min(size, self.maximum_height)) else @max(self.minimum_width, size);
        if (self.size == clamped) return;
        self.size = clamped;
        try self.base.fireChange();
    }

    pub fn getSize(self: *const PanelPart) usize {
        return self.size;
    }

    fn applyPosition(base: *Part, position: Position) !void {
        const self: *PanelPart = @fieldParentPtr("base", base);
        try self.setPosition(position);
    }

    pub fn setPosition(self: *PanelPart, position: Position) !void {
        if (self.position == position) return;
        self.position = position;
        try self.base.fireChange();
    }

    pub fn getPosition(self: *const PanelPart) Position {
        return self.position;
    }

    pub fn setHovered(self: *PanelPart, id: ?[]const u8) void {
        if (self.hovered_id) |current| {
            if (id) |wanted| {
                if (std.mem.eql(u8, current, wanted)) return;
            }
        } else if (id == null) {
            return;
        }
        self.hovered_id = id;
        self.requestRender();
    }

    /// Opens a panel container and reveals the panel. Upstream reveals the
    /// part through `layoutService.setPartHidden` in `doOpenPaneComposite`.
    pub fn openPaneComposite(self: *PanelPart, id: []const u8) !bool {
        return self.openPaneCompositeWithFocus(id, true);
    }

    pub fn openPaneCompositeWithFocus(self: *PanelPart, id: []const u8, focus: bool) !bool {
        if (self.pane.getPaneComposite(id) == null) return false;
        if (self.layout_service) |manager| if (!try self.pane.reveal(manager.interface())) return true;
        if (self.pane.active_id != null and !std.mem.eql(u8, self.pane.active_id.?, id)) {
            if (self.activeViewPaneContainer()) |container| {
                container.setFocused(false);
                container.setVisible(false);
            }
        }
        const opened = try self.pane.openPaneComposite(id, focus) orelse return false;
        try self.createViewTitleMenu(opened.id);
        if (!self.visible) {
            self.visible = true;
            try self.base.setVisible(true);
        } else {
            // The active title menu determines the new toolbar bounds.
            layoutContents(&self.base);
        }
        self.pane.setBodyVisible(true);
        if (self.activeViewPaneContainer()) |container| {
            container.setVisible(true);
            container.setFocused(self.focused);
        }
        try self.base.fireChange();
        if (focus) {
            if (self.layout_service) |manager| manager.interface().focusPart(.panel);
        }
        return true;
    }

    pub fn activePaneComposite(self: *const PanelPart) ?pane.PaneCompositeDescriptor {
        return self.pane.getActivePaneComposite();
    }

    pub fn hideActivePaneComposite(self: *PanelPart) !void {
        self.cancelDrag();
        if (self.activeViewPaneContainer()) |container| {
            container.setFocused(false);
            container.setVisible(false);
        }
        try self.pane.hideActivePaneComposite();
        if (self.visible) {
            self.visible = false;
            try self.base.setVisible(false);
        }
        self.hovered_id = null;
        try self.base.fireChange();
    }

    pub fn getPinnedPaneCompositeIds(self: *const PanelPart, allocator: Allocator) ![][]const u8 {
        return self.pane.getPinnedPaneCompositeIds(allocator);
    }

    pub fn visibleComposites(self: *const PanelPart, allocator: Allocator) ![]pane.PaneCompositeDescriptor {
        return self.pane.visibleComposites(allocator);
    }

    /// The workbench queue drives upstream's 800 ms drag-over activation.
    pub fn attachWindow(self: *PanelPart, queue: *window_mod.Queue, pointer: *ui.Pointer) void {
        self.drag_pointer = pointer;
        self.activation_task = .{ .queue = queue, .context = self, .run = onActivationDeadline };
    }

    pub fn attachStorage(self: *PanelPart, storage: storage_mod.IStorageService) void {
        self.storage = storage;
    }

    /// Reads the pinned composite order written by a previous window, like
    /// `PaneCompositeBar.updateCompositeBarItemsFromStorage`. Unknown ids are
    /// ignored and unlisted containers keep their registry order.
    pub fn restoreCompositeBarOrder(self: *PanelPart) !void {
        const storage = self.storage orelse return;
        const raw = storage.get(pinned_containers_key, .profile, null) orelse return;
        const parsed = std.json.parseFromSlice([]StoredPinnedItem, self.allocator, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        defer parsed.deinit();
        if (parsed.value.len == 0) return;

        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(self.allocator);
        for (parsed.value) |stored| try ids.append(self.allocator, stored.id);
        for (parsed.value) |stored| {
            const item = self.pane.bar.findItem(stored.id) orelse continue;
            item.pinned = stored.pinned;
            // Registered containers already have live descriptor state.
            // Cached visibility is a fallback for unknown contributions.
            if (!self.composite_bar.view_container_disposables.contains(stored.id)) item.visible = stored.visible;
        }
        if (try self.pane.bar.reorderByIds(ids.items)) self.title_signature = null;
    }

    /// Writes the current composite order to the profile key upstream
    /// `PaneCompositeBar` uses. Called after a drag reorder; pin/hide actions
    /// are not ported, so no other mutation persists.
    pub fn saveCompositeBarOrder(self: *PanelPart) !void {
        const storage = self.storage orelse return;
        var items: std.ArrayList(StoredPinnedItem) = .empty;
        defer items.deinit(self.allocator);
        for (self.pane.bar.items.items, 0..) |item, index| {
            try items.append(self.allocator, .{
                .id = item.id,
                .pinned = item.pinned,
                .visible = item.visible,
                .order = item.order orelse index,
            });
        }
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, items.items, .{});
        defer self.allocator.free(bytes);
        try storage.store(pinned_containers_key, .{ .string = bytes }, .profile, .user);
    }

    /// Port of `CompositeBar.move` + the pinned save. Returns whether the bar
    /// order changed.
    pub fn moveComposite(self: *PanelPart, composite_id: []const u8, to_composite_id: []const u8, before: bool) !bool {
        if (!self.pane.bar.moveBefore(composite_id, to_composite_id, before)) return false;
        self.title_signature = null;
        try self.saveCompositeBarOrder();
        try self.base.fireChange();
        return true;
    }

    /// Arms a tab drag and records the press for the deferred activation on
    /// release (the browser action bar triggers on click, not on press).
    pub fn pressTitleTab(self: *PanelPart, id: []const u8, event: *const ui.MouseEvent) void {
        // A fresh press abandons a previous armed/completed gesture.
        self.drag.cancel(self);
        self.pressed_tab = id;
        self.drag.arm(.{ .id = id }, event.*);
        self.captureDrag();
    }

    fn captureDrag(self: *PanelPart) void {
        if (self.activation_task.queue) |queue| queue.capturePointer(.{ .context = self, .dispatch = dragPointer, .cancel = lostCapture, .cancel_drag = cancelTitleDrag });
    }

    fn dragPointer(context: *anyopaque, input: window_mod.PointerInput) bool {
        const self: *PanelPart = @ptrCast(@alignCast(context));
        const event = input.mouseEvent();
        const handled = self.handleDragMouse(&event);
        if (self.drag.source == null) {
            if (self.activation_task.queue) |queue| queue.releasePointer(self);
        } else if (input.kind == .up) self.captureDrag();
        if (self.drag_pointer) |pointer| {
            if (self.dragActive()) {
                pointer.* = if (self.drag_target != null) .grabbing else .no_drop;
            } else if (handled) pointer.* = .default;
        }
        return handled;
    }

    fn cancelTitleDrag(context: *anyopaque) bool {
        const self: *PanelPart = @ptrCast(@alignCast(context));
        if (!self.dragActive()) return false;
        self.cancelDrag();
        return true;
    }

    fn lostCapture(context: *anyopaque) void {
        const self: *PanelPart = @ptrCast(@alignCast(context));
        self.cancelDrag();
    }

    /// Returns whether the released tab is the one that was pressed. The
    /// caller opens it; a drag cancels the press in `dragstart`.
    pub fn releaseTitleTab(self: *PanelPart, id: []const u8) bool {
        const pressed = self.pressed_tab orelse return false;
        self.pressed_tab = null;
        return std.mem.eql(u8, pressed, id);
    }

    pub fn cancelPressedTab(self: *PanelPart) void {
        self.pressed_tab = null;
    }

    pub fn dragActive(self: *const PanelPart) bool {
        return self.drag.active;
    }

    /// A pending click falls through to the title listener on release.
    pub fn handleDragMouse(self: *PanelPart, event: *const ui.MouseEvent) bool {
        const had_source = self.drag.source != null;
        const was_active = self.drag.active;
        const handled = self.drag.handleMouse(self, event.*);
        // A press that never crossed the drag threshold is a click. Leave the
        // pressed tab for the title release handler when the pointer is still
        // over the title; a release elsewhere abandons it.
        if (!handled and had_source and !was_active and event.kind == .up and !self.isTitleRow(event.x, event.y)) {
            self.pressed_tab = null;
        }
        return handled;
    }

    fn isTitleRow(self: *const PanelPart, x: usize, y: usize) bool {
        const rect = self.title_rect orelse self.base.bounds orelse return false;
        return y == rect.y.snap() and x >= rect.x.snap() and x < rect.right().snap();
    }

    pub fn cancelDrag(self: *PanelPart) void {
        if (self.activation_task.queue) |queue| queue.releasePointer(self);
        if (self.dragActive()) {
            if (self.drag_pointer) |pointer| pointer.* = .default;
        }
        self.unmountDragOverlay();
        self.pressed_tab = null;
        self.activation_task.schedule(null);
        const had_target = self.drag_target != null;
        self.drag_target = null;
        self.drag.cancel(self);
        if (had_target) {
            self.title_signature = null;
            self.base.fireChange() catch {};
        }
    }

    fn mountDragOverlay(self: *PanelPart) void {
        if (self.drag_overlay != null) return;
        const parent = self.base.parent orelse return;
        const window = ui.Window.windowOf(parent.ownerDocument()) orelse return;
        self.drag_overlay = window.addOverlay(.{
            .context = self,
            .paint = paintDragOverlay,
            .z_index = 300,
        }) catch return;
        self.drag_overlay_window = window;
    }

    fn unmountDragOverlay(self: *PanelPart) void {
        const reg = self.drag_overlay orelse return;
        self.drag_overlay = null;
        if (self.drag_overlay_window) |window| window.removeOverlay(reg);
        self.drag_overlay_window = null;
    }

    fn paintDragOverlay(context: *anyopaque, target: ui.Window.OverlayTarget) anyerror!void {
        const self: *PanelPart = @ptrCast(@alignCast(context));
        if (self.drag.dragImage(target.cols(), target.rows(), true)) |drag| {
            try target.paintDragImage(drag);
        }
    }

    /// Host for `ui.DragSession`: maps the pointer to the upstream insert
    /// target (before/after) inside the rendered tab boxes.
    pub fn dragTarget(self: *PanelPart, source: DragSource, mouse: ui.MouseEvent) ?DragTarget {
        if (!self.drag.active) return null;
        const rect = self.title_rect orelse self.base.bounds orelse return null;
        return self.dragTargetAt(rect, source.id, mouse.x, mouse.y);
    }

    pub fn dragTargetAt(self: *PanelPart, rect: ui.Rect, source_id: []const u8, x: usize, y: usize) ?DragTarget {
        if (!self.visible or self.base.title_area == null or self.title_nodes.items.len == 0) return null;
        if (y != rect.y.snap() or x < rect.x.snap() or x >= rect.right().snap()) return null;
        const first = self.title_nodes.items[0];
        const last = self.title_nodes.items[self.title_nodes.items.len - 1];
        const first_bounds = first.node.boundingRect();
        const last_bounds = last.node.boundingRect();
        const px = @as(f64, @floatFromInt(x)) + 0.5;
        if (px < first_bounds.floatX()) {
            if (std.mem.eql(u8, source_id, first.id)) return null;
            return .{ .id = first.id, .before = true };
        }
        if (px >= last_bounds.right().toFloat()) {
            if (std.mem.eql(u8, source_id, last.id)) return null;
            return .{ .id = last.id, .before = false };
        }
        for (self.title_nodes.items) |tab| {
            const bounds = tab.node.boundingRect();
            if (px < bounds.floatX() or px >= bounds.right().toFloat()) continue;
            if (std.mem.eql(u8, tab.id, source_id)) return null;
            return .{ .id = tab.id, .before = self.dragBefore(tab.id, bounds, px) };
        }
        return null;
    }

    /// Port of `CompositeActionViewItem.updateFromDragging`'s horizontal
    /// decision: the 40% edge forces the side, the 50% midpoint prefers it,
    /// and the target's previous side wins in the middle band.
    fn dragBefore(self: *const PanelPart, id: []const u8, bounds: ui.Rect, px: f64) bool {
        const left = bounds.floatX();
        const right = bounds.right().toFloat();
        const width = right - left;
        if (width <= 0) return true;
        const force_left = px <= left + width * 0.4;
        const force_right = px > right - width * 0.4;
        const prefer_left = px <= left + width * 0.5;
        const previous = if (self.drag_target) |target|
            (if (std.mem.eql(u8, target.id, id)) target.before else null)
        else
            null;
        const last_left = previous == true;
        const last_right = previous == false;
        return force_left or (prefer_left and !last_right) or (!force_right and last_left);
    }

    /// Host for `ui.DragSession`.
    pub fn dispatchDrag(self: *PanelPart, event: *CompositeDrag.Event) void {
        switch (event.kind) {
            .dragstart => {
                self.pressed_tab = null;
                if (self.titleNode(event.source.id)) |node| event.data_transfer.setDragImage(node, 0, 0);
                self.mountDragOverlay();
                self.base.fireChange() catch {};
            },
            .dragenter, .drag => {},
            .dragover => {
                const target = event.target orelse {
                    self.clearDragTarget();
                    return;
                };
                if (std.mem.eql(u8, target.id, event.source.id)) {
                    self.clearDragTarget();
                    return;
                }
                event.preventDefault();
                event.data_transfer.drop_effect = .move;
                const changed = self.drag_target == null or
                    !std.mem.eql(u8, self.drag_target.?.id, target.id) or
                    self.drag_target.?.before != target.before;
                if (changed) {
                    const target_changed = self.drag_target == null or !std.mem.eql(u8, self.drag_target.?.id, target.id);
                    self.drag_target = target;
                    if (target_changed) {
                        self.activation_task.schedule(null);
                        self.scheduleActivation();
                    }
                    self.title_signature = null;
                    self.base.fireChange() catch {};
                }
            },
            .dragleave => self.clearDragTarget(),
            .drop => {
                if (event.target) |target| {
                    if (!std.mem.eql(u8, target.id, event.source.id)) {
                        _ = self.moveComposite(event.source.id, target.id, target.before) catch false;
                    }
                }
                self.clearDragTarget();
            },
            .dragend => {
                self.unmountDragOverlay();
                self.pressed_tab = null;
                self.clearDragTarget();
                self.base.fireChange() catch {};
            },
        }
    }

    fn clearDragTarget(self: *PanelPart) void {
        self.activation_task.schedule(null);
        if (self.drag_target == null) return;
        self.drag_target = null;
        self.title_signature = null;
        self.base.fireChange() catch {};
    }

    fn titleNode(self: *const PanelPart, id: []const u8) ?*ui.Node {
        for (self.title_nodes.items) |tab| {
            if (std.mem.eql(u8, tab.id, id)) return tab.node;
        }
        return null;
    }

    fn scheduleActivation(self: *PanelPart) void {
        const queue = self.activation_task.queue orelse return;
        const target = self.drag_target orelse return;
        if (self.pane.getPaneComposite(target.id) == null) return;
        if (self.pane.active_id) |active| if (std.mem.eql(u8, active, target.id)) return;
        self.activation_task.schedule(time_compat.milliTimestamp(queue.io) + drag_activation_delay_ms);
    }

    fn onActivationDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *PanelPart = @ptrCast(@alignCast(context));
        if (!self.drag.active) return false;
        const target = self.drag_target orelse return false;
        if (self.pane.getPaneComposite(target.id) == null) return false;
        if (self.pane.active_id) |active| if (std.mem.eql(u8, active, target.id)) return false;
        return self.openPaneCompositeWithFocus(target.id, false) catch false;
    }
};

// ---------------------------------------------------------------------------
// Terminal panel title view
// ---------------------------------------------------------------------------

pub const title_height: usize = 1;

/// Content area below the panel title row.
pub fn contentRect(rect: ui.Rect) ui.Rect {
    const y = rect.y.snap();
    const height = rect.h.snap();
    return ui.Rect.fromFloats(rect.floatX(), @floatFromInt(y + title_height), rect.floatW(), @floatFromInt(height -| title_height));
}

fn upperAscii(buf: []u8, text: []const u8) []const u8 {
    const len = @min(buf.len, text.len);
    for (text[0..len], 0..) |ch, index| buf[index] = std.ascii.toUpper(ch);
    return buf[0..len];
}

/// Paints the panel outline and sash highlight decorations in panel coordinates.
pub fn renderDecorations(
    part: *PanelPart,
    shown: bool,
    rect: ui.Rect,
    position: @import("../../../services/layout/browser/layoutService.zig").Position,
    cell_borders: bool,
    glyph_frame: bool,
    highlighted: bool,
    hover: ui.Color,
    palette: ?*const theme_colors_mod.ThemeColors,
) !void {
    const panel = &part.base;
    try panel.beginDecorations();
    defer panel.endDecorations();
    if (!shown) return;
    const panel_bg = if (palette) |p| p.colorOr("panel.background", .{ .r = 30, .g = 30, .b = 33 }) else ui.Color{ .r = 30, .g = 30, .b = 33 };
    const panel_border = if (palette) |p| p.colorOr("panel.border", .{ .r = 70, .g = 70, .b = 70 }) else ui.Color{ .r = 70, .g = 70, .b = 70 };
    const framed = if (cell_borders) rect.floatW() >= 2 and rect.floatH() >= 2 else glyph_frame;
    if (framed) try panel.decorate(rect, .{ .outline = .{
        .color = panel_border,
        .background = panel_bg,
    } });
    if (highlighted) try panel.decorate(rect, .{ .rule = .{ .edge = switch (position) {
        .bottom => .top,
        .left => .right,
        .top => .bottom,
        .right => .left,
    }, .color = hover, .background = panel_bg, .highlighted = true, .preserve_text = true } });
}

/// Paints the mounted panel tabs in pane-composite order.
pub fn renderTitle(
    part: *PanelPart,
    rect: ui.Rect,
    focused: bool,
    palette: ?*const theme_colors_mod.ThemeColors,
    active_toolbar_width: usize,
) !void {
    const x = rect.x.snap();
    const y = rect.y.snap();
    const width = rect.w.snap();
    if (!part.visible or width == 0 or rect.h.snap() == 0) return;
    part.title_rect = rect;

    const parent = part.base.getContainer() orelse return;
    const doc = parent.ownerDocument();
    const window = doc.defaultView() orelse return;
    const cell_borders = window.cellBorders();

    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&x));
    hasher.update(std.mem.asBytes(&y));
    hasher.update(std.mem.asBytes(&width));
    hasher.update(std.mem.asBytes(&active_toolbar_width));
    const height = rect.h.snap();
    hasher.update(std.mem.asBytes(&height));
    const palette_ptr: usize = if (palette) |p| @intFromPtr(p) else 0;
    hasher.update(std.mem.asBytes(&palette_ptr));
    hasher.update(&[_]u8{ @intFromBool(focused), @intFromBool(part.show_labels), @intFromBool(cell_borders) });
    hasher.update(part.pane.active_id orelse "");
    hasher.update(&[_]u8{0});
    hasher.update(part.hovered_id orelse "");
    hasher.update(&[_]u8{0});
    if (part.drag_target) |target| {
        hasher.update(target.id);
        hasher.update(&[_]u8{0});
        hasher.update(&[_]u8{@intFromBool(target.before)});
    }
    for (part.pane.bar.items.items) |item| {
        hasher.update(item.id);
        hasher.update(&[_]u8{0});
        hasher.update(&[_]u8{@intFromBool(item.visible)});
        if (part.pane.getPaneComposite(item.id)) |descriptor| {
            if (!part.show_labels) {
                if (descriptor.icon) |icon| {
                    hasher.update(if (palette) |colors| colors.icon(icon) else icon.fallback);
                    hasher.update(&[_]u8{0});
                }
            }
            hasher.update(descriptor.name);
            hasher.update(&[_]u8{0});
        }
    }
    const signature = hasher.final();
    if (part.title_signature == signature) {
        try window.ensureLayout();
        return;
    }

    const focused_control = part.titleTarget(doc.focusedElement());
    const focused_id = if (focused_control) |target| target.id() else null;
    part.title_signature = null;
    part.title_nodes.clearRetainingCapacity();
    part.title_action_nodes.clearRetainingCapacity();

    const background = if (palette) |colors|
        colors.color("panel.background", .{ 30, 30, 33 })
    else
        ui.Color{ .r = 30, .g = 30, .b = 33 };
    const active_foreground = if (palette) |colors|
        colors.color("panelTitle.activeForeground", .{ 255, 255, 255 })
    else
        ui.Color{ .r = 255, .g = 255, .b = 255 };
    const inactive_foreground = if (palette) |colors|
        colors.color("panelTitle.inactiveForeground", .{ 150, 150, 150 })
    else
        ui.Color{ .r = 150, .g = 150, .b = 150 };
    const description_foreground = if (palette) |colors|
        colors.color("descriptionForeground", .{ 165, 165, 165 })
    else
        ui.Color{ .r = 165, .g = 165, .b = 165 };
    const hover_background = if (palette) |colors|
        colors.color("toolbar.hoverBackground", .{ 48, 48, 52 })
    else
        ui.Color{ .r = 48, .g = 48, .b = 52 };
    // Upstream `panelTitle.activeBorder` defaults to the active foreground;
    // the drag insert line uses `panel.dropBorder`, which defaults to it too.
    const active_border = if (palette) |colors|
        colors.colorOr("panelTitle.activeBorder", active_foreground)
    else
        active_foreground;
    const drop_border = if (palette) |colors|
        colors.colorOr("panel.dropBorder", active_foreground)
    else
        active_foreground;
    // `activityBarTop.activeBackground` applies to the checked icon tab
    // (upstream `.action-item.icon.checked`).
    const icon_active_background = if (palette) |colors|
        colors.colorOr("activityBarTop.activeBackground", colors.colorOr("activityBarTop.background", background))
    else
        background;

    const groups = part.titleActionGroups();
    const root = part.base.title_area orelse return;
    root.clearChildren();
    const bounds = part.base.bounds orelse ui.Rect{};
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatCast(rect.floatX() - bounds.floatX()) },
        .top = .{ .cells = @floatCast(rect.floatY() - bounds.floatY()) },
        .display = .flex,
        .flex_direction = .row,
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .background = background,
        .color = inactive_foreground,
    });

    const composite_row = try doc.createElement(.div);
    try composite_row.setAttribute("role", "tablist");
    const available = titleActionsStart(part, rect) -| x;
    // AbstractPaneCompositePart.layoutCompositeBar keeps at least 50px for
    // the composite bar after measuring both toolbars.
    const minimum = @import("../../../services/layout/browser/layoutService.zig").widthInCells(50);
    const composites_width = @min(available, @max(minimum, available -| active_toolbar_width));
    try composite_row.setStyle(.{ .display = .flex, .flex_direction = .row, .width = .{ .cells = @floatFromInt(composites_width) }, .height = .{ .cells = 1 }, .flex_shrink = 0, .overflow = .hidden });
    _ = try root.appendChild(composite_row);

    for (part.pane.bar.items.items) |item| {
        if (!item.visible) continue;
        const descriptor = part.pane.getPaneComposite(item.id) orelse continue;
        const badge = item.badge();
        const active = part.pane.active_id != null and std.mem.eql(u8, part.pane.active_id.?, item.id);
        const hovered = part.hovered_id != null and std.mem.eql(u8, part.hovered_id.?, item.id);
        const drag_target = part.drag_target != null and std.mem.eql(u8, part.drag_target.?.id, item.id);

        var name_buf: [96]u8 = undefined;
        const text = if (part.show_labels)
            upperAscii(&name_buf, descriptor.name)
        else if (descriptor.icon) |icon|
            (if (palette) |colors| colors.icon(icon) else icon.fallback)
        else
            "?";
        const tab = try doc.createElement(.div);
        try tab.setAttribute("role", "tab");
        try tab.setAttribute("aria-selected", if (active) "true" else "false");
        try tab.setAttribute("aria-label", descriptor.name);
        tab.setFocusable(true);
        try tab.setTabIndex(if (active) 0 else -1);
        try tab.setStyle(.{
            .pointer = .pointer,
            .position = .relative,
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .padding = .{ .left = 1, .right = 1 },
            .min_width = .{ .cells = @floatFromInt(if (part.show_labels) 3 else doc.measureText(text) + 2) },
            .background = if (active and !part.show_labels) icon_active_background else null,
            .color = if (active or hovered) active_foreground else inactive_foreground,
        });

        const label = try doc.createElement(.span);
        try label.setStyle(.{ .white_space = .nowrap, .overflow = .hidden, .text_overflow = .ellipsis });
        _ = try label.appendText(text);
        _ = try tab.appendChild(label);

        if (badge.len > 0) {
            const badge_node = try doc.createElement(.span);
            try badge_node.setStyle(.{
                .padding = .{ .left = 1 },
                .color = description_foreground,
            });
            _ = try badge_node.appendText(badge);
            _ = try tab.appendChild(badge_node);
        }

        // Upstream `.action-item.checked .active-item-indicator:before`: a
        // one-pixel top border. In cells it is a sub-cell top stroke, and it
        // is only drawn when the terminal renders cell borders; the glyph
        // fallback would paint over the tab label.
        if (active and cell_borders) {
            const indicator = try doc.createElement(.div);
            try indicator.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .cells = 1 },
                .border = .{ .top = indicator_stroke_cells },
                .border_style = .single,
                .border_color = active_border,
            });
            _ = try tab.appendChild(indicator);
        }

        // Upstream `.action-item.left/right::before/::after` insertion line.
        // Cell layout has no right anchor: the right edge uses a 100% offset
        // pulled back by a one-cell negative margin.
        if (drag_target) {
            const indicator = try doc.createElement(.div);
            try indicator.setStyle(.{
                .position = .absolute,
                .left = if (part.drag_target.?.before) .{ .cells = 0 } else .{ .percent = 100 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = 1 },
                .height = .{ .cells = 1 },
                .margin = if (part.drag_target.?.before) null else .{ .left = .{ .cells = -1 } },
                .border = if (part.drag_target.?.before) .{ .left = indicator_stroke_cells } else .{ .right = indicator_stroke_cells },
                .border_style = .single,
                .border_color = drop_border,
            });
            _ = try tab.appendChild(indicator);
        }

        _ = try composite_row.appendChild(tab);
        try part.title_nodes.append(.{ .id = item.id, .node = tab });
    }

    const spacer = try doc.createElement(.div);
    try spacer.setStyle(.{ .width = .{ .cells = @floatFromInt(available - composites_width) }, .flex_shrink = 0 });
    _ = try root.appendChild(spacer);

    for (groups) |group| for (group) |action| {
        const button = try doc.createElement(.div);
        try button.setAttribute("role", "button");
        try button.setAttribute("aria-label", action.label());
        try button.setAttribute("aria-disabled", if (action.enabled()) "false" else "true");
        button.setFocusable(true);
        try button.setTabIndex(if (part.title_action_nodes.items.len == 0) 0 else -1);
        const hovered = part.hovered_id != null and std.mem.eql(u8, part.hovered_id.?, action.id());
        try button.setStyle(.{
            .display = .flex,
            .align_items = .center,
            .justify_content = .center,
            .width = .{ .cells = title_action_width },
            .height = .{ .cells = 1 },
            .flex_shrink = 0,
            .overflow = .hidden,
            .background = if (hovered) hover_background else null,
            .color = if (action.enabled()) active_foreground else inactive_foreground,
            .pointer = if (action.enabled()) .pointer else .default,
        });
        const icon = if (menus.MenuItemAction.from(action)) |item| item.item.icon orelse "" else "";
        const label = if (titleActionIcon(icon, action.checked())) |value|
            (if (palette) |colors| colors.icon(value) else value.fallback)
        else
            action.label();
        _ = try button.appendText(label);
        _ = try root.appendChild(button);
        try part.title_action_nodes.append(.{ .id = action.id(), .node = button });
    };

    if (focused_id) |id| {
        const items = if (focused_control.?.action) part.title_action_nodes.items else part.title_nodes.items;
        for (items) |item| if (std.mem.eql(u8, id, item.id)) {
            _ = item.node.focus();
            break;
        };
    }
    try window.ensureLayout();
    part.title_signature = signature;
}

/// Terminal presentation of the panel title actions. The menu action keeps its
/// upstream icon ID; the inventory supplies the matching codicon and fallback.
fn titleActionIcon(icon: []const u8, checked: ?bool) ?icon_presentation.Icon {
    if (std.mem.eql(u8, icon, "panel-maximize")) {
        return if (checked == true)
            icon_presentation.codicon(codicons.Codicon.screenNormal, "⊟")
        else
            icon_presentation.codicon(codicons.Codicon.screenFull, "⊞");
    }
    if (std.mem.eql(u8, icon, "panel-close")) return icon_presentation.codicon(codicons.Codicon.close, "×");
    if (std.mem.eql(u8, icon, "group-by-ref-type")) return icon_presentation.codicon(codicons.Codicon.groupByRefType, "≣");
    if (std.mem.eql(u8, icon, "ungroup-by-ref-type")) return icon_presentation.codicon(codicons.Codicon.ungroupByRefType, "≡");
    if (std.mem.eql(u8, icon, "list-flat")) return icon_presentation.codicon(codicons.Codicon.listFlat, "≡");
    if (std.mem.eql(u8, icon, "list-tree")) return icon_presentation.codicon(codicons.Codicon.listTree, "⊢");
    return null;
}

/// First column after the composite titles and their badges.
pub fn titleContentEnd(part: *const PanelPart, rect: ui.Rect) usize {
    const x = rect.x.snap();
    const root = part.base.title_area orelse return x;
    const window = root.ownerDocument().defaultView() orelse return x;
    const last = part.title_nodes.getLastOrNull() orelse return x;
    const box = window.box_tree.find(last.node) orelse return x;
    const row = box.parent orelse return x;
    return row.rect.right().min(box.rect.right()).snap();
}

const title_action_width = 3;

/// Panel navigation actions occupy the right-hand end of the one-cell title.
/// The active composite toolbar uses the remaining cells before this boundary.
pub fn titleActionsStart(part: *const PanelPart, rect: ui.Rect) usize {
    const groups = part.titleActionGroups();
    const count = groups[0].len + groups[1].len;
    const reserve = if (count == 0) 0 else count * title_action_width + 1;
    return rect.x.snap() + (rect.w.snap() -| reserve);
}

pub fn hitTitleAction(part: *const PanelPart, rect: ui.Rect, x: usize, y: usize) ?[]const u8 {
    if (y != rect.y.snap() or x < rect.x.snap() or x >= rect.right().snap()) return null;
    const target = part.titleTargetAt(x, y) orelse return null;
    return if (target.action) target.id() else null;
}

pub fn hitTest(part: *const PanelPart, rect: ui.Rect, x: usize, y: usize) ?[]const u8 {
    if (y != rect.y.snap() or x < rect.x.snap() or x >= rect.right().snap()) return null;
    const target = part.titleTargetAt(x, y) orelse return null;
    return if (!target.action) target.id() else null;
}

test "panelPart: opening a composite reveals the panel" {
    const allocator = std.testing.allocator;
    var part = PanelPart.init(allocator);
    defer part.deinit();

    try part.pane.addPaneComposite(.{ .id = "workbench.panel.markers", .name = "Problems", .order = 0, .icon = .{ .theme_icon = .{ .id = "warning" }, .fallback = "!" } });
    try part.pane.addPaneComposite(.{ .id = "terminal", .name = "Terminal", .order = 3, .icon = .{ .theme_icon = .{ .id = "terminal" }, .fallback = ">" } });

    try std.testing.expect(!part.isVisible());
    try std.testing.expect(try part.openPaneComposite("terminal"));
    try std.testing.expect(part.isVisible());
    try std.testing.expectEqualStrings("terminal", part.activePaneComposite().?.id);

    try part.hideActivePaneComposite();
    try std.testing.expect(!part.isVisible());
    try std.testing.expectEqualStrings("terminal", part.pane.getLastActivePaneCompositeId());

    try part.setSize(1);
    try std.testing.expectEqual(@as(usize, 2), part.getSize());
    try part.setPosition(.bottom);
    try std.testing.expectEqual(Position.bottom, part.getPosition());
}

fn addFourPanelTabs(part: *PanelPart) !void {
    try part.pane.addPaneComposite(.{ .id = "workbench.panel.markers", .name = "Problems", .order = 0, .icon = .{ .theme_icon = .{ .id = "warning" }, .fallback = "!" } });
    try part.pane.addPaneComposite(.{ .id = "workbench.panel.output", .name = "Output", .order = 1, .icon = .{ .theme_icon = .{ .id = "output" }, .fallback = "≡" } });
    try part.pane.addPaneComposite(.{ .id = "workbench.panel.repl", .name = "Debug Console", .order = 2, .icon = .{ .theme_icon = .{ .id = "debug-console" }, .fallback = "▣" } });
    try part.pane.addPaneComposite(.{ .id = "terminal", .name = "Terminal", .order = 3, .icon = .{ .theme_icon = .{ .id = "terminal" }, .fallback = ">" } });
}

test "panelPart: title order, badges and hit testing" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 100, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var activities = ActivityService.init(allocator);
    defer activities.deinit();
    var part = PanelPart.init(allocator);
    defer part.deinit();
    try part.bindActivities(&activities);
    try part.base.create(doc.root.?);
    try addFourPanelTabs(&part);
    part.visible = true;
    _ = try part.pane.openPaneComposite("workbench.panel.markers", true);

    const rect = ui.Rect.fromFloats(0, 0, 100, 2);
    try activities.showViewContainerActivity("workbench.panel.markers", .{ .id = "markers", .badge = .{ .description = "✖ 8 ⚠ 0" } });
    try renderTitle(&part, rect, true, null, 0);
    try window.paintFrame();

    const row = try window.grid().rowText(allocator, 0);
    defer allocator.free(row);
    const problems_index = std.mem.indexOf(u8, row, "PROBLEMS") orelse return error.TestUnexpectedResult;
    const output_index = std.mem.indexOf(u8, row, "OUTPUT") orelse return error.TestUnexpectedResult;
    const debug_index = std.mem.indexOf(u8, row, "DEBUG CONSOLE") orelse return error.TestUnexpectedResult;
    const terminal_index = std.mem.indexOf(u8, row, "TERMINAL") orelse return error.TestUnexpectedResult;
    try std.testing.expect(problems_index < output_index);
    try std.testing.expect(output_index < debug_index);
    try std.testing.expect(debug_index < terminal_index);
    try std.testing.expect(std.mem.indexOf(u8, row, "\u{2716}") != null);
    try std.testing.expectEqualStrings(" PROBLEMS", row[0 .. problems_index + "PROBLEMS".len]);
    try std.testing.expect(std.mem.indexOfScalar(u8, row, '>') == null);
    const problems_col = part.title_nodes.items[0].node.boundingRect().x.snap() + 1;
    const terminal_col = part.title_nodes.items[3].node.boundingRect().x.snap() + 1;
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }), window.grid().fg[problems_col]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 150, .g = 150, .b = 150 }), window.grid().fg[terminal_col]);
    try std.testing.expectEqual(window.grid().bg[terminal_col], window.grid().bg[problems_col]);
    try std.testing.expectEqual(@as(u16, 0), window.grid().attrs[problems_col] & ui.cell.Attr.underline);

    try std.testing.expectEqualStrings("workbench.panel.markers", hitTest(&part, rect, problems_col, 0).?);
    try std.testing.expectEqualStrings("terminal", hitTest(&part, rect, terminal_col, 0).?);
    try std.testing.expect(hitTest(&part, rect, problems_col, 1) == null);

    _ = try part.openPaneComposite("terminal");
    try renderTitle(&part, rect, false, null, 0);
    try window.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 150, .g = 150, .b = 150 }), window.grid().fg[problems_col]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }), window.grid().fg[terminal_col]);
    try std.testing.expectEqual(@as(u16, 0), window.grid().attrs[terminal_col] & ui.cell.Attr.underline);
}

test "panelPart: active tab paints the panelTitle.activeBorder top stroke" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 100, .rows = 2 });
    defer window.deinit();
    window.setCellBorders(true);
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = PanelPart.init(allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    try addFourPanelTabs(&part);
    part.visible = true;
    _ = try part.pane.openPaneComposite("workbench.panel.output", true);

    const rect = ui.Rect.fromFloats(0, 0, 100, 2);
    try renderTitle(&part, rect, true, null, 0);
    try window.paintFrame();

    const output_bounds = part.title_nodes.items[1].node.boundingRect();
    const problems_bounds = part.title_nodes.items[0].node.boundingRect();
    const stroke = window.grid().borderSetAt(output_bounds.x.snap(), 0).strokeAt(ui.cell_border.Segment.top) orelse return error.MissingActiveBorder;
    try std.testing.expectEqual(ui.cell_border.ColorValue{ .rgb = .{ .r = 255, .g = 255, .b = 255 } }, stroke.color);
    try std.testing.expect(window.grid().borderSetAt(problems_bounds.x.snap(), 0).strokeAt(ui.cell_border.Segment.top) == null);
}

test "panelPart: title focus navigation activates only on keyboard activation" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 100, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = PanelPart.init(allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    try addFourPanelTabs(&part);
    part.visible = true;
    _ = try part.openPaneComposite("workbench.panel.markers");
    const Location = @import("../../../common/views.zig").ViewContainerLocation;
    const Service = struct {
        part: *PanelPart,
        fn open(context: *anyopaque, id: []const u8, _: Location, _: bool) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.part.openPaneComposite(id);
        }
        fn active(_: *anyopaque, _: Location) ?pane.PaneCompositeDescriptor {
            return null;
        }
        fn lastActive(_: *anyopaque, _: Location) ?[]const u8 {
            return null;
        }
        fn restoreLastActive(_: *anyopaque, _: Location, _: ?[]const u8) void {}
        fn visibleIds(_: *anyopaque, _: Location, a: std.mem.Allocator) anyerror![][]const u8 {
            return a.alloc([]const u8, 0);
        }
        fn hideActive(_: *anyopaque, _: Location) anyerror!void {}
    };
    var service: Service = .{ .part = &part };
    part.panes = .{
        .context = &service,
        .allocator = allocator,
        .open_composite = Service.open,
        .active_composite = Service.active,
        .last_active_id = Service.lastActive,
        .restore_last_active_id = Service.restoreLastActive,
        .visible_ids = Service.visibleIds,
        .hide_active = Service.hideActive,
    };

    const rect = ui.Rect.fromFloats(0, 0, 100, 2);
    try renderTitle(&part, rect, true, null, 0);
    try window.paintFrame();
    const markers_tab = part.title_nodes.items[0].node;
    const output_tab = part.title_nodes.items[1].node;
    try std.testing.expect(markers_tab.focus());
    try std.testing.expectEqual(@as(?*ui.Node, markers_tab), doc.focusedElement());

    _ = doc.dispatchKey(.right, .{});
    try std.testing.expectEqual(@as(?*ui.Node, output_tab), doc.focusedElement());
    try std.testing.expectEqualStrings("workbench.panel.markers", part.activePaneComposite().?.id);

    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqualStrings("workbench.panel.output", part.activePaneComposite().?.id);
}

test "panelPart: drag targets follow the upstream 40/50 percent rule" {
    const allocator = std.testing.allocator;
    var window = try ui.Window.init(allocator, .{ .cols = 100, .rows = 2 });
    defer window.deinit();
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = PanelPart.init(allocator);
    defer part.deinit();
    try part.base.create(doc.root.?);
    try addFourPanelTabs(&part);
    part.visible = true;
    _ = try part.pane.openPaneComposite("workbench.panel.markers", true);
    const rect = ui.Rect.fromFloats(0, 0, 100, 2);
    try renderTitle(&part, rect, true, null, 0);
    try window.paintFrame();

    const output = part.title_nodes.items[1];
    const bounds = output.node.boundingRect();
    const left = bounds.x.snap();
    const right = bounds.right().snap();

    // Dragging Terminal before the first tab targets Problems/before.
    const first = part.title_nodes.items[0].node.boundingRect();
    const head = part.dragTargetAt(rect, "terminal", first.x.snap() -| 1, 0).?;
    try std.testing.expectEqualStrings("workbench.panel.markers", head.id);
    try std.testing.expect(head.before);
    // The trailing empty composite area targets the last tab/after.
    const last = part.title_nodes.items[3].node.boundingRect();
    const tail = part.dragTargetAt(rect, "workbench.panel.markers", last.right().snap() + 1, 0).?;
    try std.testing.expectEqualStrings("terminal", tail.id);
    try std.testing.expect(!tail.before);
    // Left/right halves inside Output follow the 40/50 rule.
    const output_left = part.dragTargetAt(rect, "terminal", left, 0).?;
    try std.testing.expectEqualStrings("workbench.panel.output", output_left.id);
    try std.testing.expect(output_left.before);
    const output_right = part.dragTargetAt(rect, "terminal", right -| 1, 0).?;
    try std.testing.expectEqualStrings("workbench.panel.output", output_right.id);
    try std.testing.expect(!output_right.before);
    // The source tab is never a valid target.
    try std.testing.expect(part.dragTargetAt(rect, "workbench.panel.output", left + 1, 0) == null);
    try std.testing.expect(part.dragTargetAt(rect, "terminal", left + 1, 1) == null);
}

test "panelPart: a tab drag reorders, paints feedback and persists the order" {
    const allocator = std.testing.allocator;
    const storage = try storage_mod.StorageService.init(allocator);
    defer storage.deinit();
    const storage_api = storage.interface();

    var window = try ui.Window.init(allocator, .{ .cols = 100, .rows = 2 });
    defer window.deinit();
    window.setCellBorders(true);
    const doc = window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = PanelPart.init(allocator);
    defer part.deinit();
    part.attachStorage(storage_api);
    try part.base.create(doc.root.?);
    try addFourPanelTabs(&part);
    part.visible = true;
    _ = try part.pane.openPaneComposite("workbench.panel.markers", true);
    const rect = ui.Rect.fromFloats(0, 0, 100, 2);
    part.base.bounds = rect;
    try renderTitle(&part, rect, true, null, 0);
    try window.paintFrame();

    const terminal_bounds = part.title_nodes.items[3].node.boundingRect();
    const start_x = part.title_nodes.items[0].node.boundingRect().x.snap() + 1;
    var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = start_x, .y = 0 };
    part.pressTitleTab("workbench.panel.markers", &down);
    var moved = ui.MouseEvent{ .kind = .move, .button = .left, .x = start_x + 3, .y = 0 };
    try std.testing.expect(part.handleDragMouse(&moved));
    try std.testing.expect(part.dragActive());
    const drag_image = part.drag.data_transfer.image orelse return error.MissingDragImage;
    const source_bounds = part.title_nodes.items[0].node.boundingRect();
    try std.testing.expectEqual(source_bounds.w.snap(), drag_image.cols);
    try std.testing.expectEqual(@as(usize, 1), drag_image.rows);
    const drag_row = try drag_image.rowText(allocator, 0);
    defer allocator.free(drag_row);
    try std.testing.expect(std.mem.indexOf(u8, drag_row, "PROBLEMS") != null);

    moved.x = terminal_bounds.x.snap() + 1;
    try std.testing.expect(part.handleDragMouse(&moved));
    try std.testing.expectEqualStrings("terminal", part.drag_target.?.id);
    try std.testing.expect(part.drag_target.?.before);
    // Re-rendering paints the insertion line on the target tab.
    try renderTitle(&part, rect, true, null, 0);
    try window.paintFrame();
    try std.testing.expect(window.grid().borderSetAt(terminal_bounds.x.snap(), 0).strokeAt(ui.cell_border.Segment.left) != null);

    // The after-target uses the tab's right edge.
    part.drag_target = .{ .id = "terminal", .before = false };
    part.title_signature = null;
    try renderTitle(&part, rect, true, null, 0);
    try window.paintFrame();
    try std.testing.expect(window.grid().borderSetAt(terminal_bounds.right().snap() -| 1, 0).strokeAt(ui.cell_border.Segment.right) != null);
    part.drag_target = .{ .id = "terminal", .before = true };
    part.title_signature = null;

    var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = moved.x, .y = 0 };
    try std.testing.expect(part.handleDragMouse(&up));
    try std.testing.expect(!part.dragActive());
    try std.testing.expect(part.drag_target == null);
    try std.testing.expectEqualStrings("workbench.panel.output", part.pane.bar.items.items[0].id);
    try std.testing.expectEqualStrings("workbench.panel.repl", part.pane.bar.items.items[1].id);
    try std.testing.expectEqualStrings("workbench.panel.markers", part.pane.bar.items.items[2].id);
    try std.testing.expectEqualStrings("terminal", part.pane.bar.items.items[3].id);

    // The new window restores the pinned order from profile storage.
    const saved = storage.get(pinned_containers_key, .profile, null) orelse return error.MissingPinnedOrder;
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"terminal\"") != null);
    var restored = PanelPart.init(allocator);
    defer restored.deinit();
    restored.attachStorage(storage_api);
    try addFourPanelTabs(&restored);
    try restored.restoreCompositeBarOrder();
    try std.testing.expectEqualStrings("workbench.panel.output", restored.pane.bar.items.items[0].id);
    try std.testing.expectEqualStrings("workbench.panel.repl", restored.pane.bar.items.items[1].id);
    try std.testing.expectEqualStrings("workbench.panel.markers", restored.pane.bar.items.items[2].id);
    try std.testing.expectEqualStrings("terminal", restored.pane.bar.items.items[3].id);
}
