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
// trailing title cells. A merged single view's ViewTitle menu runs in a
// scoped context with `view` set to the view id and supplies the title
// toolbar: the header filter widget, a selection submenu rendered as a
// `ui.Select`, icon actions, hidden/secondary actions in a More Actions menu,
// and a trailing separator before the PanelTitle actions. Floating panels and
// the composite-bar overflow switcher are not ported.
// The UI hover style replaces workbench/browser/media/style.css :hover for
// toolbar buttons. Only tab hover participates in rebuilding the title.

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
const base_actions = @import("../../../../base/common/actions.zig");
const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const FilterWidget = @import("../views/viewFilter.zig").FilterWidget;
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
    title_nodes: std.ArrayList(TitleNode),
    title_action_nodes: std.ArrayList(TitleNode),
    /// Owned copies of the action ids currently stored in `title_action_nodes`.
    /// The ids originate in a live menu arena that is replaced on context
    /// changes; keeping the last rendered nodes clickable must not leave
    /// dangling id slices behind.
    title_action_id_storage: std.ArrayList([]u8) = .empty,
    menu_service: ?*menus.MenuService = null,
    context_keys: ?*const @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService = null,
    context_menu: ?context_menus.IContextMenuService = null,
    title_menu: ?*menus.Menu = null,
    view_title_menus: std.StringHashMapUnmanaged(*menus.Menu) = .empty,
    view_title_contexts: std.StringHashMapUnmanaged(*@import("../../../../platform/contextkey/common/contextkey.zig").ScopedContextKeyService) = .empty,
    /// The merged view's channel selection submenu renders through a reusable
    /// `ui.Select` control in the title toolbar. `title_select_actions` maps
    /// each rendered option back to the current menu action.
    title_select: ?*ui.Select = null,
    title_select_actions: std.ArrayList(IAction) = .empty,
    title_select_signature: ?u64 = null,
    /// Inputs used to build the current title elements.
    title_signature: ?u64 = null,
    /// Profile storage for the pinned composite order (upstream
    /// `PaneCompositeBar.pinnedViewContainersKey`).
    storage: ?storage_mod.IStorageService = null,
    /// Window deadline used by the upstream 800 ms drag-over activation.
    activation_task: window_mod.Task = .{},
    drag_pointer: ?*ui.Pointer = null,
    /// Tab drag session and the current insert target. The part owns the
    /// DOM drag ghost node and the target/insertion feedback.
    drag: CompositeDrag = .{},
    drag_target: ?DragTarget = null,
    drag_ghost: ?*ui.Node = null,
    drag_ghost_width: usize = 0,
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
            .title_nodes = .empty,
            .title_action_nodes = .empty,
            .title_action_id_storage = .empty,
            .title_select_actions = .empty,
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

    fn activateTitle(self: *PanelPart, target: TitleTarget, press: bool) void {
        if (target.action) {
            const node = target.items[target.index].node;
            self.runTitleActionAt(target.id(), .rect(node.boundingRect(), press)) catch {};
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
            const item = target orelse return self.setHovered(null);
            self.setHovered(if (item.action) null else item.id());
            return;
        }
        if (event.button != .left) return;
        if (event.kind == .up and (target == null or target.?.action)) self.cancelPressedTab();
        const item = target orelse return;
        event.preventDefault();
        event.stopPropagation();
        if (event.kind == .down) {
            if (item.action) {
                self.activateTitle(item, true);
            } else {
                // The drag session can outlive the label that received the press.
                var sample = event.*;
                sample.target = null;
                sample.current_target = null;
                self.pressTitleTab(item.id(), &sample);
            }
        } else if (!item.action and self.releaseTitleTab(item.id())) {
            self.activateTitle(item, false);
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
            self.activateTitle(item, false);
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
        self.title_nodes.deinit(self.allocator);
        self.clearTitleActionNodes();
        self.title_action_nodes.deinit(self.allocator);
        self.title_action_id_storage.deinit(self.allocator);
        self.destroyTitleSelect();
        self.title_select_actions.deinit(self.allocator);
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
        var view_contexts = self.view_title_contexts.valueIterator();
        while (view_contexts.next()) |scope| scope.*.deinit();
        self.view_title_contexts.deinit(self.allocator);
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
        const scope = try keys.createScoped(@ptrCast(view_id.ptr));
        errdefer scope.deinit();
        const context_view_id: []const u8 = if (body.single_view) |single| single.id else view_id;
        scope.setValue("view", .{ .string = context_view_id });
        const menu = try service.createMenu(self.allocator, menu_id, scope.asContext());
        errdefer {
            menu.deinit();
            self.allocator.destroy(menu);
        }
        _ = try menu.onDidChange.listenSignal(self, onTitleMenuChanged);
        try self.view_title_menus.put(self.allocator, view_id, menu);
        errdefer _ = self.view_title_menus.remove(view_id);
        try self.view_title_contexts.put(self.allocator, view_id, scope);
        errdefer _ = self.view_title_contexts.remove(view_id);
        try self.onTitleMenuChanged();
    }

    fn onTitleMenuChanged(self: *PanelPart) !void {
        // Keep the current action nodes attached until the next title render.
        // Context changes can invalidate the menu after the title was rendered
        // in this frame; clearing the hit-test metadata immediately would leave
        // the rendered buttons unclickable for that frame. The render loop
        // clears and rebuilds the nodes after `title_signature` invalidation.
        // Selection option handles belong to the old menu arena, so drop them
        // until the next render repopulates the mapping.
        self.title_select_actions.clearRetainingCapacity();
        self.title_signature = null;
        try self.base.fireChange();
    }

    fn navigationActions(menu: ?*menus.Menu) []const IAction {
        for ((menu orelse return &.{}).getActions()) |group| {
            if (std.mem.eql(u8, group.id, "navigation")) return group.actions;
        }
        return &.{};
    }

    fn viewTitleMenu(self: *const PanelPart) ?*menus.Menu {
        const id = self.pane.active_id orelse return null;
        return self.view_title_menus.get(id);
    }

    fn activeHeaderFilter(self: *const PanelPart) ?pane.CompositeBody.HeaderFilter {
        const body = self.pane.activeBody() orelse return null;
        const filter = body.header_filter orelse return null;
        if (!filter.should_show(filter.context)) return null;
        return filter;
    }

    fn primaryActionHidden(action: IAction) bool {
        const item = menus.MenuItemAction.from(action) orelse return false;
        return item.hidden;
    }

    fn selectionWidth(submenu: *const menus.SubmenuItemAction) usize {
        var max_label: usize = 0;
        var found = false;
        for (submenu.actions) |action| {
            if (base_actions.Separator.isSeparator(action)) continue;
            found = true;
            max_label = @max(max_label, ui.text.width(action.label()));
        }
        if (!found) return 0;
        return std.math.clamp(max_label + 4, select_min_width, select_max_width);
    }

    fn viewToolbarHasSecondary(part: *const PanelPart) bool {
        const menu = part.viewTitleMenu() orelse return false;
        for (menu.getActions()) |group| {
            if (!std.mem.eql(u8, group.id, "navigation") and group.actions.len > 0) return true;
        }
        for (navigationActions(menu)) |action| if (primaryActionHidden(action)) return true;
        return false;
    }

    const ToolbarLayout = struct {
        filter: ?pane.CompositeBody.HeaderFilter = null,
        filter_width: usize = 0,
        select_width: usize = 0,
        action_count: usize = 0,
        more: bool = false,
        has_view: bool = false,
        separator: usize = 0,
        global_count: usize = 0,
        reserve: usize = 0,
    };

    fn computeToolbarLayout(part: *const PanelPart, rect: ui.Rect) ToolbarLayout {
        var layout: ToolbarLayout = .{};
        if (part.activeHeaderFilter()) |filter| {
            layout.filter = filter;
            layout.filter_width = filter_default_width;
        }
        if (part.viewTitleMenu()) |menu| {
            for (navigationActions(menu)) |action| {
                if (primaryActionHidden(action)) continue;
                if (menus.SubmenuItemAction.from(action)) |submenu| {
                    if (submenu.is_selection) {
                        const width = selectionWidth(submenu);
                        if (width > 0) layout.select_width = width;
                        continue;
                    }
                }
                layout.action_count += 1;
            }
            layout.more = part.viewToolbarHasSecondary();
        }
        layout.has_view = layout.filter_width > 0 or layout.select_width > 0 or layout.action_count > 0 or layout.more;
        if (part.title_menu) |menu| layout.global_count = navigationActions(menu).len;
        if (layout.has_view and layout.global_count > 0) layout.separator = separator_width;
        if (!layout.has_view and layout.global_count == 0) {
            layout.reserve = 0;
            return layout;
        }
        const base = layout.filter_width + layout.select_width + layout.action_count * title_action_width + @as(usize, if (layout.more) title_action_width else 0);
        var reserve = base + layout.separator + layout.global_count * title_action_width + right_padding;
        const max_toolbar = rect.w.snap() -| title_tabs_min_width;
        if (reserve > max_toolbar) {
            var excess = reserve - max_toolbar;
            if (layout.filter_width > 0) {
                const cut = @min(excess, layout.filter_width -| filter_min_width);
                layout.filter_width -= cut;
                excess -= cut;
            }
            if (excess > 0 and layout.select_width > 0) {
                const cut = @min(excess, layout.select_width -| select_min_width);
                layout.select_width -= cut;
                excess -= cut;
            }
            const shrunk_base = layout.filter_width + layout.select_width + layout.action_count * title_action_width + @as(usize, if (layout.more) title_action_width else 0);
            reserve = shrunk_base + layout.separator + layout.global_count * title_action_width + right_padding;
        }
        layout.reserve = reserve;
        return layout;
    }

    fn findTitleAction(self: *const PanelPart, id: []const u8) ?IAction {
        if (self.viewTitleMenu()) |menu| for (menu.getActions()) |group| for (group.actions) |action| {
            if (std.mem.eql(u8, action.id(), id)) return action;
        };
        if (self.title_menu) |menu| for (menu.getActions()) |group| for (group.actions) |action| {
            if (std.mem.eql(u8, action.id(), id)) return action;
        };
        return null;
    }

    fn titleActionNode(self: *const PanelPart, id: []const u8) ?*ui.Node {
        for (self.title_action_nodes.items) |entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry.node;
        }
        return null;
    }

    pub fn titleActionTooltip(self: *const PanelPart, id: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, id, more_action_id)) return "More Actions...";
        const action = self.findTitleAction(id) orelse return null;
        return if (action.tooltip().len != 0) action.tooltip() else action.label();
    }

    fn showSubmenuMenu(self: *PanelPart, submenu: *const menus.SubmenuItemAction, anchor: context_menus.Anchor) !void {
        const service = self.context_menu orelse return;
        const menu = try context_menus.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) anyerror!void {}
        }.run);
        errdefer menu.deinit();
        try menu.appendActions(submenu.actions);
        try service.showContextMenu(menu, anchor);
    }

    fn showMoreActionsMenu(self: *PanelPart, anchor: context_menus.Anchor) !void {
        const service = self.context_menu orelse return;
        const menu = try context_menus.Menu.init(self.allocator, @as(u8, 0), struct {
            fn run(_: *u8, _: []const u8) anyerror!void {}
        }.run);
        errdefer menu.deinit();
        var hidden: std.ArrayList(IAction) = .empty;
        defer hidden.deinit(self.allocator);
        if (self.viewTitleMenu()) |view_menu| {
            for (navigationActions(view_menu)) |action| {
                if (primaryActionHidden(action)) try hidden.append(self.allocator, action);
            }
            if (hidden.items.len > 0) try menu.appendActions(hidden.items);
            for (view_menu.getActions()) |group| {
                if (std.mem.eql(u8, group.id, "navigation") or group.actions.len == 0) continue;
                if (menu.items.items.len != 0) try menu.separator();
                try menu.appendActions(group.actions);
            }
        }
        if (menu.items.items.len == 0) {
            menu.deinit();
            return;
        }
        try service.showContextMenu(menu, anchor);
    }

    fn runTitleActionAt(self: *PanelPart, id: []const u8, anchor: ?context_menus.Anchor) !void {
        if (std.mem.eql(u8, id, more_action_id)) {
            const node = self.titleActionNode(id) orelse return;
            try self.showMoreActionsMenu(anchor orelse context_menus.Anchor.rect(node.boundingRect(), false));
            return;
        }
        const action = self.findTitleAction(id) orelse return;
        if (menus.SubmenuItemAction.from(action)) |submenu| {
            if (submenu.is_selection) return;
            const node = self.titleActionNode(id) orelse return;
            try self.showSubmenuMenu(submenu, anchor orelse context_menus.Anchor.rect(node.boundingRect(), false));
            return;
        }
        if (action.enabled()) try action.execute(null);
    }

    pub fn runTitleAction(self: *PanelPart, id: []const u8) !void {
        return self.runTitleActionAt(id, null);
    }

    fn destroyTitleSelect(self: *PanelPart) void {
        if (self.title_select) |select| {
            select.deinit();
            self.allocator.destroy(select);
            self.title_select = null;
        }
        self.title_select_signature = null;
        self.title_select_actions.clearRetainingCapacity();
    }

    fn clearTitleActionNodes(self: *PanelPart) void {
        for (self.title_action_id_storage.items) |id| self.allocator.free(id);
        self.title_action_id_storage.clearRetainingCapacity();
        self.title_action_nodes.clearRetainingCapacity();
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
        self.context_menu = if (@hasField(@TypeOf(services), "context_menu")) services.context_menu else null;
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
            sash_css.activeColor(if (palette) |colors| colors.sashHoverBorder() else null),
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
        self.destroyDragGhost();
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

    fn createDragGhost(self: *PanelPart, source: *ui.Node) void {
        self.destroyDragGhost();
        const doc = source.ownerDocument();
        const root = doc.root orelse return;
        const width = @min(source.boundingRect().w.snap(), doc.cols);
        if (width == 0) return;

        const ghost = doc.createElement(.div) catch return;
        errdefer ghost.remove();
        const source_style = source.style();
        const title_bg = if (self.base.title_area) |area| area.style().background else null;
        const pad_h: usize = if (source_style.padding) |p|
            @intFromFloat(@max(0, (p.left orelse 0) + (p.right orelse 0)))
        else
            0;
        ghost.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(width -| pad_h) },
            .height = .{ .cells = 1 },
            .z_index = 300,
            .pointer_events = .none,
            .display = .flex,
            .flex_direction = .row,
            .align_items = .center,
            .overflow = .hidden,
            .padding = source_style.padding,
            .background = source_style.background orelse title_bg,
            .color = source_style.color,
        }) catch return;

        var child = source.firstChild();
        while (child) |item| : (child = item.nextSibling()) {
            if (!item.isElement()) continue;
            if (item.style().position == .absolute) continue;
            const span = doc.createElement(.span) catch return;
            span.setStyle(item.style()) catch return;
            if (item.firstChild()) |text_node| {
                if (text_node.kind() == .text) {
                    _ = span.appendText(text_node.textData()) catch return;
                }
            }
            _ = ghost.appendChild(span) catch return;
        }
        _ = root.appendChild(ghost) catch return;
        self.drag_ghost = ghost;
        self.drag_ghost_width = width;
        self.positionDragGhost();
    }

    fn positionDragGhost(self: *PanelPart) void {
        const ghost = self.drag_ghost orelse return;
        const doc = ghost.ownerDocument();
        const origin = self.drag.dragImageOrigin(doc.cols, doc.rows, self.drag_ghost_width, 1, true);
        var style = ghost.style();
        style.left = .{ .cells = @floatFromInt(origin.x) };
        style.top = .{ .cells = @floatFromInt(origin.y) };
        if (!std.meta.eql(style, ghost.style())) ghost.setStyle(style) catch {};
    }

    fn destroyDragGhost(self: *PanelPart) void {
        const ghost = self.drag_ghost orelse return;
        self.drag_ghost = null;
        self.drag_ghost_width = 0;
        ghost.remove();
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
                if (self.titleNode(event.source.id)) |node| self.createDragGhost(node);
                self.base.fireChange() catch {};
            },
            .drag => self.positionDragGhost(),
            .dragenter => {},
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
                self.destroyDragGhost();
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
    const is_gui = if (panel.parent) |parent| parent.ownerDocument().viewport.mode == .gui else false;
    const edge: @TypeOf(@as(ui.dom.Decoration, .{ .rule = .{ .edge = .top, .color = panel_border, .background = panel_bg } }).rule.edge) = switch (position) {
        .bottom => .top,
        .left => .right,
        .top => .bottom,
        .right => .left,
    };
    if (is_gui) {
        try panel.decorate(rect, .{ .rule = .{
            .edge = edge,
            .color = if (highlighted) hover else panel_border,
            .background = panel_bg,
            .highlighted = highlighted,
            .preserve_text = true,
        } });
    } else {
        const framed = if (cell_borders) rect.floatW() >= 2 and rect.floatH() >= 2 else glyph_frame;
        if (framed) try panel.decorate(rect, .{ .outline = .{
            .color = panel_border,
            .background = panel_bg,
        } });
        if (highlighted) try panel.decorate(rect, .{ .rule = .{ .edge = edge, .color = hover, .background = panel_bg, .highlighted = true, .preserve_text = true } });
    }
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
    const toolbar = part.computeToolbarLayout(rect);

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
    hasher.update(std.mem.asBytes(&toolbar.reserve));
    if (part.viewTitleMenu()) |menu| for (menu.getActions()) |group| for (group.actions) |action| {
        hashTitleAction(&hasher, action);
    };
    if (part.title_menu) |menu| for (menu.getActions()) |group| for (group.actions) |action| {
        hashTitleAction(&hasher, action);
    };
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

    const focused_element = doc.focusedElement();
    const focused_control = part.titleTarget(focused_element);
    // Like ActionBar.clear, preserve focus only when the bar owns it. The
    // old button's ID storage is released before its replacement is built.
    const focused_id = if (focused_control) |target| try part.allocator.dupe(u8, target.id()) else null;
    defer if (focused_id) |id| part.allocator.free(id);
    const filter_focused = if (toolbar.filter) |filter| blk: {
        const widget = filter.widget(filter.context) orelse break :blk false;
        break :blk widget.hasFocus();
    } else false;
    const select_focused = if (part.title_select) |select| blk: {
        const node = select.currentElement() orelse break :blk false;
        break :blk focused_element != null and node.contains(focused_element);
    } else false;
    part.title_signature = null;
    part.title_nodes.clearRetainingCapacity();
    part.clearTitleActionNodes();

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
    const available = width -| toolbar.reserve;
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
                .border = .{ .top = if (doc.viewport.mode == .gui) 1.0 else indicator_stroke_cells },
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
        try part.title_nodes.append(part.allocator, .{ .id = item.id, .node = tab });
    }

    const spacer = try doc.createElement(.div);
    try spacer.setStyle(.{ .width = .{ .cells = @floatFromInt(available - composites_width) }, .flex_shrink = 0 });
    _ = try root.appendChild(spacer);

    if (toolbar.filter) |filter| {
        if (filter.widget(filter.context)) |widget| {
            if (toolbar.filter_width > 0) {
                const wrapper = try doc.createElement(.div);
                try wrapper.setStyle(.{
                    .position = .relative,
                    .width = .{ .cells = @floatFromInt(toolbar.filter_width) },
                    .height = .{ .cells = 1 },
                    .flex_shrink = 0,
                    .overflow = .hidden,
                });
                _ = try root.appendChild(wrapper);
                const input_bg = if (palette) |colors| colors.color("input.background", .{ 60, 60, 60 }) else ui.Color{ .r = 60, .g = 60, .b = 60 };
                const input_fg = if (palette) |colors| colors.color("input.foreground", .{ 204, 204, 204 }) else ui.Color{ .r = 204, .g = 204, .b = 204 };
                const badge_fg = if (palette) |colors| colors.color("badge.foreground", .{ 255, 255, 255 }) else ui.Color{ .r = 255, .g = 255, .b = 255 };
                const badge_bg = if (palette) |colors| colors.color("badge.background", .{ 77, 77, 77 }) else ui.Color{ .r = 77, .g = 77, .b = 77 };
                widget.layout(
                    wrapper,
                    ui.Rect{},
                    ui.Rect.fromFloats(0, 0, @floatFromInt(toolbar.filter_width), 1),
                    input_fg,
                    input_bg,
                    badge_fg,
                    badge_bg,
                    palette,
                );
            }
        }
    }
    var selection_rendered = false;
    if (part.viewTitleMenu()) |view_menu| {
        for (PanelPart.navigationActions(view_menu)) |action| {
            if (PanelPart.primaryActionHidden(action)) continue;
            if (menus.SubmenuItemAction.from(action)) |submenu| {
                if (submenu.is_selection) {
                    selection_rendered = true;
                    _ = try renderTitleSelect(part, root, doc, submenu, toolbar.select_width, palette, active_foreground, hover_background);
                    continue;
                }
            }
            _ = try renderTitleActionButton(part, root, doc, action, palette, hover_background, active_foreground, inactive_foreground);
        }
    }
    if (!selection_rendered) part.destroyTitleSelect();
    if (toolbar.more) {
        _ = try renderMoreActionsButton(part, root, doc, palette, hover_background, active_foreground);
    }
    if (toolbar.separator > 0) {
        const separator = try doc.createElement(.div);
        try separator.setStyle(.{
            .display = .flex,
            .align_items = .center,
            .justify_content = .center,
            .width = .{ .cells = @floatFromInt(toolbar.separator) },
            .height = .{ .cells = 1 },
            .flex_shrink = 0,
            .overflow = .hidden,
            .color = description_foreground,
            .dim = true,
        });
        _ = try separator.appendText("│");
        _ = try root.appendChild(separator);
    }
    if (part.title_menu) |panel_menu| {
        for (PanelPart.navigationActions(panel_menu)) |action| {
            _ = try renderTitleActionButton(part, root, doc, action, palette, hover_background, active_foreground, inactive_foreground);
        }
    }

    if (focused_id) |id| {
        const items = if (focused_control.?.action) part.title_action_nodes.items else part.title_nodes.items;
        for (items) |item| if (std.mem.eql(u8, id, item.id)) {
            _ = item.node.focus();
            break;
        };
    }
    if (filter_focused) {
        if (toolbar.filter) |filter| if (filter.widget(filter.context)) |widget| widget.focus();
    }
    if (select_focused) {
        if (part.title_select) |select| {
            if (select.currentElement()) |node| _ = node.focus();
        }
    }
    try window.ensureLayout();
    part.title_signature = signature;
}

fn hashTitleAction(hasher: *std.hash.Wyhash, action: IAction) void {
    hasher.update(action.id());
    hasher.update(&[_]u8{0});
    hasher.update(action.label());
    hasher.update(&[_]u8{0});
    const checked = action.checked();
    hasher.update(&[_]u8{
        @intFromBool(action.enabled()),
        @intFromBool(checked orelse false),
        @intFromBool(checked != null),
    });
    if (menus.MenuItemAction.from(action)) |item| {
        if (item.item.icon) |icon| {
            hasher.update(icon);
            hasher.update(&[_]u8{0});
        }
        hasher.update(&[_]u8{@intFromBool(item.hidden)});
    } else if (menus.SubmenuItemAction.from(action)) |submenu| {
        if (submenu.icon) |icon| {
            hasher.update(icon);
            hasher.update(&[_]u8{0});
        }
        hasher.update(&[_]u8{@intFromBool(submenu.is_selection)});
        for (submenu.actions) |child| {
            hasher.update(child.label());
            hasher.update(&[_]u8{0});
            const child_checked = child.checked();
            hasher.update(&[_]u8{
                @intFromBool(child.enabled()),
                @intFromBool(child_checked orelse false),
                @intFromBool(child_checked != null),
            });
        }
    }
}

fn resolveTitleActionIcon(action: IAction, palette: ?*const theme_colors_mod.ThemeColors) ?[]const u8 {
    var icon: []const u8 = "";
    if (menus.MenuItemAction.from(action)) |item| {
        icon = item.item.icon orelse "";
        if (action.checked() == true) {
            if (item.item.toggle_info) |info| if (info.icon) |toggle_icon| {
                icon = toggle_icon;
            };
        }
    } else if (menus.SubmenuItemAction.from(action)) |submenu| {
        icon = submenu.icon orelse "";
    }
    if (titleActionIcon(icon, action.checked())) |value| {
        return if (palette) |colors| colors.icon(value) else value.fallback;
    }
    return null;
}

fn renderTitleActionButton(
    part: *PanelPart,
    root: *ui.Node,
    doc: *ui.Document,
    action: IAction,
    palette: ?*const theme_colors_mod.ThemeColors,
    hover_background: ui.Color,
    active_foreground: ui.Color,
    inactive_foreground: ui.Color,
) !*ui.Node {
    const button = try doc.createElement(.div);
    try button.setAttribute("role", "button");
    const tooltip = if (action.tooltip().len != 0) action.tooltip() else action.label();
    try button.setAttribute("aria-label", tooltip);
    try button.setAttribute("aria-disabled", if (action.enabled()) "false" else "true");
    button.setFocusable(true);
    try button.setTabIndex(if (part.title_action_nodes.items.len == 0) 0 else -1);
    if (action.enabled()) try button.setHoverStyle(.{ .background = hover_background });
    try button.setStyle(.{
        .display = .flex,
        .align_items = .center,
        .justify_content = .center,
        .width = .{ .cells = title_action_width },
        .height = .{ .cells = 1 },
        .flex_shrink = 0,
        .overflow = .hidden,
        .color = if (action.enabled()) active_foreground else inactive_foreground,
        .pointer = if (action.enabled()) .pointer else .default,
        .dim = if (!action.enabled()) true else null,
    });
    const label = resolveTitleActionIcon(action, palette) orelse action.label();
    _ = try button.appendText(label);
    _ = try root.appendChild(button);
    const owned_id = try part.allocator.dupe(u8, action.id());
    errdefer part.allocator.free(owned_id);
    try part.title_action_id_storage.append(part.allocator, owned_id);
    try part.title_action_nodes.append(part.allocator, .{ .id = owned_id, .node = button });
    return button;
}

fn renderMoreActionsButton(
    part: *PanelPart,
    root: *ui.Node,
    doc: *ui.Document,
    palette: ?*const theme_colors_mod.ThemeColors,
    hover_background: ui.Color,
    active_foreground: ui.Color,
) !*ui.Node {
    const button = try doc.createElement(.div);
    try button.setAttribute("role", "button");
    try button.setAttribute("aria-label", "More Actions...");
    try button.setAttribute("aria-haspopup", "menu");
    button.setFocusable(true);
    try button.setTabIndex(if (part.title_action_nodes.items.len == 0) 0 else -1);
    try button.setHoverStyle(.{ .background = hover_background });
    try button.setStyle(.{
        .display = .flex,
        .align_items = .center,
        .justify_content = .center,
        .width = .{ .cells = title_action_width },
        .height = .{ .cells = 1 },
        .flex_shrink = 0,
        .overflow = .hidden,
        .color = active_foreground,
        .pointer = .pointer,
    });
    const icon = icon_presentation.codicon(codicons.Codicon.ellipsis, "…");
    const glyph = if (palette) |colors| colors.icon(icon) else icon.fallback;
    _ = try button.appendText(glyph);
    _ = try root.appendChild(button);
    const owned_id = try part.allocator.dupe(u8, more_action_id);
    errdefer part.allocator.free(owned_id);
    try part.title_action_id_storage.append(part.allocator, owned_id);
    try part.title_action_nodes.append(part.allocator, .{ .id = owned_id, .node = button });
    return button;
}

fn onTitleSelectChange(context: ?*anyopaque, _: *ui.UiEvent) void {
    const part: *PanelPart = @ptrCast(@alignCast(context orelse return));
    const select = part.title_select orelse return;
    const index = select.selectedIndex() orelse return;
    if (index >= part.title_select_actions.items.len) return;
    const action = part.title_select_actions.items[index];
    if (!action.enabled()) return;
    action.execute(null) catch {};
}

fn renderTitleSelect(
    part: *PanelPart,
    root: *ui.Node,
    doc: *ui.Document,
    submenu: *const menus.SubmenuItemAction,
    width: usize,
    palette: ?*const theme_colors_mod.ThemeColors,
    foreground: ui.Color,
    hover_background: ui.Color,
) !?*ui.Node {
    _ = foreground;
    _ = hover_background;
    var options: std.ArrayList(ui.SelectOption) = .empty;
    defer options.deinit(part.allocator);
    part.title_select_actions.clearRetainingCapacity();
    try part.title_select_actions.ensureTotalCapacity(part.allocator, submenu.actions.len);
    var selected: usize = 0;
    var selected_found = false;
    var options_hasher = std.hash.Wyhash.init(0);
    for (submenu.actions) |action| {
        if (base_actions.Separator.isSeparator(action)) continue;
        const label = action.label();
        try options.append(part.allocator, .{
            .label = label,
            .value = action.id(),
            .disabled = !action.enabled(),
        });
        try part.title_select_actions.append(part.allocator, action);
        options_hasher.update(label);
        options_hasher.update(&[_]u8{0});
        options_hasher.update(action.id());
        options_hasher.update(&[_]u8{0});
        options_hasher.update(&[_]u8{@intFromBool(action.enabled())});
        if (action.checked() == true and !selected_found) {
            selected = part.title_select_actions.items.len - 1;
            selected_found = true;
        }
    }
    if (width == 0 or options.items.len == 0) {
        part.destroyTitleSelect();
        return null;
    }
    if (part.title_select) |select| {
        if (select.currentElement() == null) part.destroyTitleSelect();
    }
    const input_bg = if (palette) |colors| colors.color("input.background", .{ 60, 60, 60 }) else ui.Color{ .r = 60, .g = 60, .b = 60 };
    const dropdown_fg = if (palette) |colors| colors.color("dropdown.foreground", .{ 204, 204, 204 }) else ui.Color{ .r = 204, .g = 204, .b = 204 };
    const focus_bg = if (palette) |colors| colors.color("inputOption.activeBackground", .{ 0, 85, 125 }) else ui.Color{ .r = 0, .g = 85, .b = 125 };
    const popup_bg = if (palette) |colors| colors.color("dropdown.background", .{ 60, 60, 60 }) else ui.Color{ .r = 60, .g = 60, .b = 60 };
    const popup_border = if (palette) |colors| colors.color("dropdown.border", .{ 110, 110, 110 }) else ui.Color{ .r = 110, .g = 110, .b = 110 };
    const popup_active_bg = if (palette) |colors| colors.colorOr("list.activeSelectionBackground", colors.color("quickInputList.focusBackground", .{ 4, 57, 94 })) else ui.Color{ .r = 4, .g = 57, .b = 94 };
    const popup_active_fg = if (palette) |colors| colors.color("list.activeSelectionForeground", .{ 255, 255, 255 }) else ui.Color{ .r = 255, .g = 255, .b = 255 };
    const option_sig = options_hasher.final();
    if (part.title_select == null) {
        const select = try part.allocator.create(ui.Select);
        errdefer part.allocator.destroy(select);
        select.* = ui.Select.init(part.allocator);
        errdefer select.deinit();
        select.borderless = true;
        select.color = dropdown_fg;
        select.background = input_bg;
        select.focus_background = focus_bg;
        select.popup_background = popup_bg;
        select.popup_color = dropdown_fg;
        select.popup_border_color = popup_border;
        select.popup_selected_background = popup_bg;
        select.popup_selected_color = dropdown_fg;
        select.popup_active_background = popup_active_bg;
        select.popup_active_color = popup_active_fg;
        try select.setOptions(options.items);
        _ = select.select(selected);
        const node = try select.build(doc, width);
        try node.addEventListener(.{ .context = part, .change = onTitleSelectChange });
        part.title_select = select;
        part.title_select_signature = option_sig;
    } else {
        const select = part.title_select.?;
        select.color = dropdown_fg;
        select.background = input_bg;
        select.focus_background = focus_bg;
        select.popup_background = popup_bg;
        select.popup_color = dropdown_fg;
        select.popup_border_color = popup_border;
        select.popup_selected_background = popup_bg;
        select.popup_selected_color = dropdown_fg;
        select.popup_active_background = popup_active_bg;
        select.popup_active_color = popup_active_fg;
        if (part.title_select_signature != option_sig) {
            try select.setOptions(options.items);
            part.title_select_signature = option_sig;
        }
        _ = select.select(selected);
    }
    const select = part.title_select.?;
    const node = select.currentElement() orelse return null;
    select.width = width;
    var style = node.style();
    style.width = .{ .cells = @floatFromInt(width) };
    style.height = .{ .cells = 1 };
    style.background = if (select.focused) select.focus_background orelse select.background else select.background;
    style.color = select.color;
    try node.setStyle(style);
    _ = try root.appendChild(node);
    return node;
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
    if (std.mem.eql(u8, icon, "clear-all")) return icon_presentation.codicon(codicons.Codicon.clearAll, "×");
    if (std.mem.eql(u8, icon, "lock")) return icon_presentation.codicon(codicons.Codicon.lock, "L");
    if (std.mem.eql(u8, icon, "unlock")) return icon_presentation.codicon(codicons.Codicon.unlock, "U");
    if (std.mem.eql(u8, icon, "gear")) return icon_presentation.codicon(codicons.Codicon.gear, "⚙");
    if (std.mem.eql(u8, icon, "go-to-file")) return icon_presentation.codicon(codicons.Codicon.goToFile, "⇥");
    if (std.mem.eql(u8, icon, "empty-window")) return icon_presentation.codicon(codicons.Codicon.emptyWindow, "□");
    return null;
}

/// First column after the composite titles and their badges.
pub fn titleContentEnd(part: *const PanelPart, rect: ui.Rect) usize {
    const x = rect.x.snap();
    if (part.base.title_area == null) return x;
    const last = part.title_nodes.getLastOrNull() orelse return x;
    const row = last.node.parent orelse return x;
    const last_rect = last.node.boundingRect();
    const row_rect = row.boundingRect();
    if (last_rect.isEmpty() or row_rect.isEmpty()) return x;
    return row_rect.right().min(last_rect.right()).snap();
}

const title_action_width: usize = 3;
const more_action_id = "toolbar.toggle.more";
const filter_default_width: usize = 25;
const filter_min_width: usize = 8;
const select_min_width: usize = 14;
const select_max_width: usize = 28;
const separator_width: usize = 3;
const right_padding: usize = 1;
const title_tabs_min_width: usize = @import("../../../services/layout/browser/layoutService.zig").widthInCells(50);

/// Panel navigation actions occupy the right-hand end of the one-cell title.
/// The active composite toolbar uses the remaining cells before this boundary.
pub fn titleActionsStart(part: *const PanelPart, rect: ui.Rect) usize {
    const reserve = part.computeToolbarLayout(rect).reserve;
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
    const ghost = part.drag_ghost orelse return error.MissingDragGhost;
    try window.ensureLayout();
    const source_bounds = part.title_nodes.items[0].node.boundingRect();
    try std.testing.expectEqual(source_bounds.w.snap(), ghost.boundingRect().w.snap());
    try std.testing.expectEqual(@as(usize, 1), ghost.boundingRect().h.snap());
    const drag_row = try ghost.textContentAlloc(allocator);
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
