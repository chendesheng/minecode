// Port of the terminal subset of
// `src/vs/workbench/browser/parts/views/viewPaneContainer.ts`.
//
// The container supplies the terminal PaneView layout and header interactions.
// Each mounted pane owns a body element. DOM focusin tracks the last focused
// pane, and bubbling pointer events reach the view's terminal list or widget.
// Its cell-based list operations still use the view's viewport bounds.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const sash_css = @import("../../../../base/browser/ui/sash/sash_css.zig");
const sash_ui = @import("../../../../base/browser/ui/sash/sash.zig");
const MouseEventFactory = sash_ui.MouseEventFactory;
const views = @import("../../../common/views.zig");
const model_mod = @import("../../../services/views/common/viewContainerModel.zig");
const view_pane = @import("./viewPane.zig");
const split_view = @import("../../../../base/browser/ui/splitview/splitview.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const theme_colors_mod = @import("../../themeColors.zig");

const Menu = @import("../../../../platform/contextview/browser/contextMenuHandler.zig").Menu;
const MenuService = @import("../../../../platform/actions/common/menuService.zig").MenuService;
const IContext = @import("../../../../platform/contextkey/common/contextkey.zig").IContext;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;

pub const Pane = struct {
    id: []const u8,
    title: []const u8,
    context: *anyopaque,
    /// A contributed pane normally is the view. A lazy owner supplies
    /// the same resolver used by its input listeners.
    get_view: ?*const fn (*anyopaque) ?*anyopaque = null,
    create_view: ?*const fn (*anyopaque) anyerror!void = null,
    mount: ?*const fn (*anyopaque, *ui.Node) anyerror!void = null,
    render_body: *const fn (context: *anyopaque, rect: ui.Rect, focused: bool) anyerror!void,
    set_icon_presenter: ?*const fn (*anyopaque, ?@import("../../../../platform/theme/common/iconPresentation.zig").IIconPresenter) void = null,
    handle_key: *const fn (context: *anyopaque, event: *ui.KeyEvent) anyerror!bool,
    set_focused: ?*const fn (*anyopaque, bool) void = null,
    set_visible: ?*const fn (*anyopaque, bool) void = null,
    set_body_visible: ?*const fn (*anyopaque, bool) void = null,
    append_secondary_actions: ?*const fn (*anyopaque, *Menu, *MenuService, IContext) anyerror!void = null,
    handle_mouse: *const fn (context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) anyerror!bool,
    pointer_at: ?*const fn (*anyopaque, *const ui.MouseEvent, ui.Rect) ui.Pointer = null,
    clear_hover: ?*const fn (*anyopaque) void = null,
    title_actions: *const fn (context: *anyopaque) []const views.TitleAction,
    overflow_action_id: ?[]const u8 = null,
    show_actions: view_pane.ShowActions = .default,
    run_title_action: ?*const fn (context: *anyopaque, id: []const u8) void = null,
    /// Upstream `Pane.onDidChangeExpansionState`. The view descriptor model
    /// owns the collapsed flag, so the container reports effective expansion
    /// (including the single-view merge) at the transition instead of on a
    /// separate Pane object.
    on_did_change_expansion_state: ?*const fn (*anyopaque, bool) void = null,
    /// Upstream `Pane.onDidChange`: `null` is the `undefined` payload fired by
    /// the minimum/maximum/header-visible setters. Expansion reports the pane's
    /// last expanded size, matching `setExpanded`'s payload.
    on_did_change: ?*const fn (*anyopaque, ?usize) void = null,
    /// Upstream `IPaneOptions.minimumBodySize` / `maximumBodySize`. The
    /// terminal defaults match the existing one-row minimum and unbounded
    /// maximum; callers can override per pane.
    minimum_body_size: usize = 1,
    maximum_body_size: usize = std.math.maxInt(usize),
    /// Upstream `Pane.headerVisible`. A hidden header gives its row to the
    /// pane body, just like `Pane.headerSize` returning 0.
    header_visible: bool = true,

    /// A view may be created after its registration. Resolve it at the event
    /// boundary so replacing it never leaves a stale listener.
    pub fn Input(comptime T: type, comptime resolve: fn (*anyopaque) ?*T) type {
        return struct {
            pub fn getView(ctx: *anyopaque) ?*anyopaque {
                return resolve(ctx) orelse return null;
            }

            pub fn key(ctx: *anyopaque, event: *ui.KeyEvent) anyerror!bool {
                const view = resolve(ctx) orelse return false;
                return view.handleBodyKey(event);
            }
            pub fn mouse(ctx: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) anyerror!bool {
                const view = resolve(ctx) orelse return false;
                return view.onBodyMouse(event, rect);
            }
            pub fn pointer(ctx: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) ui.Pointer {
                const view = resolve(ctx) orelse return .default;
                return view.bodyPointer(event, rect);
            }
            pub fn clear(ctx: *anyopaque) void {
                if (resolve(ctx)) |view| view.clearHover();
            }
        };
    }
};

pub const Section = struct {
    id: []const u8,
    header_rect: ui.Rect,
    body_rect: ui.Rect,
    collapsed: bool,
    merged: bool,
};

pub const Hit = union(enum) {
    toggle: []const u8,
    action: struct { id: []const u8, action: []const u8 },
    body: []const u8,
};

pub const DropDestination = struct { container: *ViewPaneContainer, rect: ui.Rect };

pub const HeaderEvent = union(enum) {
    handled,
    action: []const u8,
    context_menu: []const u8,
};

/// Container-level counterpart of `Pane.onDidChangeExpansionState`: the
/// terminal pane descriptor has no object identity, so the event carries the
/// descriptor id.
pub const ExpansionStateChange = struct { id: []const u8, expanded: bool };

/// Container-level counterpart of `Pane.onDidChange`: the descriptor id and
/// the same `number | undefined` payload, represented as `?usize`.
pub const PaneChange = struct { id: []const u8, size: ?usize };

/// Port of `Orientation` from `src/vs/base/browser/ui/sash/sash.ts`.
pub const Orientation = enum { vertical, horizontal };

/// Port of `DEFAULT_PANE_HEADER_SIZE` / `setGlobalPaneHeaderSize` from
/// `src/vs/base/browser/ui/splitview/paneview.ts`. Terminal panes measure the
/// header in cells; one row matches the previous fixed header height.
pub const DEFAULT_PANE_HEADER_SIZE: usize = 1;
var global_pane_header_size: usize = DEFAULT_PANE_HEADER_SIZE;

pub fn setGlobalPaneHeaderSize(size: usize) void {
    global_pane_header_size = size;
}

pub fn globalPaneHeaderSize() usize {
    return global_pane_header_size;
}

const HeaderPress = struct {
    id: []const u8,
    x: usize,
    y: usize,
};

const DropTarget = struct {
    id: []const u8,
    position: model_mod.ViewContainerModel.DropPosition,

    fn previewRect(self: DropTarget, section: Section, orientation: Orientation) ui.Rect {
        const top = if (section.merged) section.body_rect.floatY() else section.header_rect.floatY();
        const height = section.header_rect.floatH() + section.body_rect.floatH();
        if (orientation == .horizontal) {
            const width = section.header_rect.floatW();
            const first_half = @ceil(width / 2);
            return ui.Rect.fromFloats(if (self.position == .before or width == 1) section.header_rect.floatX() else section.header_rect.floatX() + first_half, top, if (self.position == .before or width == 1) first_half else width - first_half, height);
        }
        const first_half = @ceil(height / 2);
        return ui.Rect.fromFloats(section.header_rect.floatX(), if (self.position == .before or height == 1) top else top + first_half, section.header_rect.floatW(), if (self.position == .before or height == 1) first_half else height - first_half);
    }
};

const Sash = struct {
    rect: ui.Rect,
    first: usize,
    second: usize,
};

const SashDrag = struct {
    index: usize,
    state: split_view.SashDragState,
    views: [2]split_view.ViewSize,
};

pub const ViewPaneContainer = struct {
    const PaneVisibility = struct {
        view: bool = false,
        body: bool = false,
        expanded: bool = false,
        element: ?*ui.Node = null,
        expanded_size: ?usize = null,
        minimum_body_size: usize = 1,
        maximum_body_size: usize = std.math.maxInt(usize),
        header_visible: bool = true,
    };

    allocator: Allocator,
    io: std.Io,
    location: views.ViewContainerLocation = .sidebar,
    model: *model_mod.ViewContainerModel,
    panes: std.ArrayList(Pane),
    headers: std.ArrayList(view_pane.Header),
    sections: std.ArrayList(Section),
    active_id: ?[]const u8 = null,
    element: ?*ui.Node = null,
    fixed_header: ?Pane = null,
    fixed_header_element: ?*ui.Node = null,
    fixed_header_rect: ui.Rect = .{},
    fixed_header_focused: bool = false,
    visible: bool = false,
    visibility: std.ArrayList(PaneVisibility),
    model_listeners: [5]?SignalSubscription = @splat(null),
    on_title_area_update: Emitter(void),
    on_did_change_view_focus: @import("../../../services/views/common/viewsService.zig").ViewFocusEmitter,
    on_did_change_view_visibility: @import("../../../services/views/common/viewsService.zig").ViewVisibilityEmitter,
    on_did_change_expansion_state: Emitter(ExpansionStateChange),
    on_did_change: Emitter(PaneChange),
    boundary_sashes: ?sash_ui.IBoundarySashes = null,
    layout_bounds: ?ui.Rect = null,
    orientation: Orientation = .vertical,
    container_menu_action: ?views.TitleAction = null,
    merge_view_with_container_when_single_view: bool = true,
    always_show_header_actions: bool = false,
    focused_header: ?[]const u8 = null,
    focused: bool = false,
    focused_body: ?[]const u8 = null,
    focused_action: ?usize = null,
    hovered_pane: ?[]const u8 = null,
    header_press: ?HeaderPress = null,
    header_events: ?MouseEventFactory = null,
    header_host: ?struct {
        context: *anyopaque,
        action: *const fn (*anyopaque, *ViewPaneContainer, HeaderEvent, *ui.MouseEvent) void,
        drop: *const fn (*anyopaque, *ViewPaneContainer, *ui.MouseEvent) bool,
    } = null,
    dragging_header: bool = false,
    drop_target: ?DropTarget = null,
    drop_activity: ?ui.Rect = null,
    native_outline: bool = false,
    sashes: std.ArrayList(Sash) = .empty,
    sash_body: @import("../../../../base/browser/ui/viewBody.zig").ViewBody = .{},
    sash_nodes: std.ArrayList(*ui.Node) = .empty,
    drop_overlay: ?*ui.Node = null,
    sash_hovered: ?usize = null,
    sash_dragging: ?SashDrag = null,
    sash_events: ?MouseEventFactory = null,
    last_sash_click: ?struct { index: usize, time: i64 } = null,
    body_rows: std.ArrayList(usize) = .empty,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        model: *model_mod.ViewContainerModel,
        panes: []const Pane,
    ) !*ViewPaneContainer {
        const self = try allocator.create(ViewPaneContainer);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .model = model,
            .panes = .empty,
            .visibility = .empty,
            .on_title_area_update = .init(allocator),
            .on_did_change_view_focus = .init(allocator),
            .on_did_change_view_visibility = .init(allocator),
            .on_did_change_expansion_state = .init(allocator),
            .on_did_change = .init(allocator),
            .headers = .empty,
            .sections = .empty,
        };
        errdefer {
            self.panes.deinit(self.allocator);
            self.visibility.deinit(self.allocator);
            for (self.headers.items) |*header| header.deinit();
            self.headers.deinit(self.allocator);
            self.sections.deinit(self.allocator);
            self.on_title_area_update.deinit();
            self.on_did_change_view_focus.deinit();
            self.on_did_change_view_visibility.deinit();
            self.on_did_change_expansion_state.deinit();
            self.on_did_change.deinit();
            for (self.model_listeners) |listener| if (listener) |value| value.dispose();
        }
        try self.panes.appendSlice(self.allocator, panes);
        try self.visibility.resize(self.allocator, panes.len);
        @memset(self.visibility.items, .{});
        for (panes) |pane| try self.headers.append(allocator, view_pane.Header.init(allocator, pane.title));
        const merged = self.isMergedView();
        for (self.visibility.items, panes) |*state, pane| {
            state.expanded = merged or !model.isCollapsed(pane.id);
            state.minimum_body_size = pane.minimum_body_size;
            state.maximum_body_size = pane.maximum_body_size;
            state.header_visible = pane.header_visible;
        }
        self.active_id = model.activeView();
        self.model_listeners[0] = try model.on_did_add_visible_view_descriptors.listenSignal(self, onModelVisibilityChanged);
        self.model_listeners[1] = try model.on_did_remove_visible_view_descriptors.listenSignal(self, onModelVisibilityChanged);
        self.model_listeners[2] = try model.on_did_move_visible_view_descriptors.listenSignal(self, onModelVisibilityChanged);
        self.model_listeners[3] = try model.on_did_change_collapsed.listenSignal(self, onModelVisibilityChanged);
        self.model_listeners[4] = try model.on_did_restore_state.listenSignal(self, onModelVisibilityChanged);
        return self;
    }

    /// Invoke the registered view constructor when its descriptor becomes
    /// visible. Native body mounting can follow later, after layout.
    fn createVisibleViews(self: *ViewPaneContainer) !void {
        for (self.panes.items) |pane| {
            const create_view = pane.create_view orelse continue;
            if (self.model.isVisible(pane.id)) try create_view(pane.context);
        }
    }

    pub fn create(self: *ViewPaneContainer, parent: *ui.Node) !void {
        try self.createVisibleViews();
        if (self.element) |element| {
            if (element.parent != parent) _ = try parent.appendChild(element);
            return;
        }
        const element = try parent.ownerDocument().createElement(.div);
        _ = try parent.appendChild(element);
        errdefer element.remove();
        element.setFocusable(true);
        try element.setTabIndex(-1);
        try element.addEventListener(.{ .context = self, .key_down = onKeyDown, .mouse_move = onHeaderMouse, .mouse_leave = onMouseLeave, .mouse_down = onHeaderMouse, .click = onHeaderMouse });
        self.element = element.retain();
    }

    /// Releases the header surfaces and lists. The owner destroys the struct,
    /// matching the other terminal view objects.
    pub fn deinit(self: *ViewPaneContainer) void {
        self.cancelHeaderDrag();
        self.cancelSashDrag();
        self.setVisible(false);
        if (self.element) |element| {
            element.remove();
            element.release();
        }
        for (self.model_listeners) |listener| if (listener) |value| value.dispose();
        self.on_title_area_update.deinit();
        self.on_did_change_view_focus.deinit();
        self.on_did_change_view_visibility.deinit();
        self.on_did_change_expansion_state.deinit();
        self.on_did_change.deinit();
        if (self.fixed_header_element) |element| {
            element.remove();
            element.release();
        }
        for (self.visibility.items) |state| if (state.element) |element| {
            element.remove();
            element.release();
        };
        self.visibility.deinit(self.allocator);
        self.panes.deinit(self.allocator);
        for (self.headers.items) |*header| header.deinit();
        self.headers.deinit(self.allocator);
        self.sections.deinit(self.allocator);
        self.sashes.deinit(self.allocator);
        self.sash_nodes.deinit(self.allocator);
        self.body_rows.deinit(self.allocator);
        self.sash_body.deinit();
        self.* = undefined;
    }

    /// Upstream ViewPaneContainer.addPanes/removePanes: runtime extension
    /// contributions mount through the same header and visibility pipeline.
    /// The descriptor must already be registered with the container model.
    pub fn addPane(self: *ViewPaneContainer, pane: Pane) !void {
        if (self.paneIndex(pane.id) != null) return error.AlreadyRegistered;
        try self.panes.ensureUnusedCapacity(self.allocator, 1);
        try self.visibility.ensureUnusedCapacity(self.allocator, 1);
        try self.headers.ensureUnusedCapacity(self.allocator, 1);
        self.panes.appendAssumeCapacity(pane);
        self.visibility.appendAssumeCapacity(.{
            .expanded = self.isMergedView() or !self.model.isCollapsed(pane.id),
            .minimum_body_size = pane.minimum_body_size,
            .maximum_body_size = pane.maximum_body_size,
            .header_visible = pane.header_visible,
        });
        self.headers.appendAssumeCapacity(view_pane.Header.init(self.allocator, pane.title));
        // If the model's visibility event preceded the factory mount, deliver
        // the pane's initial state now rather than waiting for layout.
        if (self.focused_body != null and idEquals(self.focused_body, pane.id)) {
            self.bodyFocusChanged(pane, true);
        }
        self.updateBodyVisibility();
        self.updateTitleArea();
    }

    /// Resolve on demand. Lazy owners can replace their view while the
    /// pane stays mounted, including during a workspace switch.
    pub fn getView(self: *const ViewPaneContainer, id: []const u8) ?*anyopaque {
        if (self.fixed_header) |header| {
            if (std.mem.eql(u8, header.id, id)) return header.context;
        }
        const descriptor = self.model.activeViewDescriptor(id) orelse return null;
        const pane = &self.panes.items[self.paneIndex(descriptor.id) orelse return null];
        if (pane.get_view) |get| return get(pane.context);
        return pane.context;
    }

    pub fn setPaneTitle(self: *ViewPaneContainer, id: []const u8, title: []const u8) void {
        const index = self.paneIndex(id) orelse return;
        self.panes.items[index].title = title;
        self.headers.items[index].title = title;
        self.updateTitleArea();
    }

    /// The caller deregisters the descriptor before releasing the pane owner.
    /// Drop all retained interaction references synchronously.
    pub fn removePane(self: *ViewPaneContainer, id: []const u8) void {
        const index = self.paneIndex(id) orelse return;
        const pane = self.panes.items[index];
        const previous = self.visibility.items[index];
        if (previous.element) |element| {
            element.remove();
            element.release();
        }
        if (previous.body) {
            self.visibility.items[index].body = false;
            self.bodyVisibilityChanged(pane, false);
        }
        if (previous.view) if (pane.set_visible) |callback| callback(pane.context, false);
        if (idEquals(self.focused_body, id)) {
            self.bodyFocusChanged(pane, false);
            self.focused_body = null;
        }
        if (idEquals(self.active_id, id)) self.active_id = null;
        if (idEquals(self.focused_header, id)) self.focused_header = null;
        if (idEquals(self.hovered_pane, id)) self.hovered_pane = null;
        self.focused_action = null;
        self.cancelHeaderDrag();
        self.sash_hovered = null;
        self.cancelSashDrag();
        self.last_sash_click = null;
        self.sections.clearRetainingCapacity();
        self.sashes.clearRetainingCapacity();
        self.body_rows.clearRetainingCapacity();
        _ = self.panes.orderedRemove(index);
        _ = self.visibility.orderedRemove(index);
        var header = self.headers.orderedRemove(index);
        header.deinit();
        self.onModelVisibilityChanged() catch {};
    }

    /// ViewPane.onDidChangeBodyVisibility: an expanded view is visible only
    /// when its containing composite is visible. The single merged view has
    /// no collapsible header and is always expanded. Model mutations and
    /// composite visibility events drive this transition, never rendering.
    pub fn setVisible(self: *ViewPaneContainer, visible: bool) void {
        if (self.visible == visible) return;
        self.visible = visible;
        if (!visible) {
            self.setFocused(false);
            self.cancelHeaderDrag();
            self.cancelSashDrag();
            if (self.element) |element| element.remove();
        }
        self.updateBodyVisibility();
    }

    fn onModelVisibilityChanged(self: *ViewPaneContainer) !void {
        if (self.visible) try self.createVisibleViews();
        // A changed section order invalidates the two adjacent pane indices.
        self.cancelSashDrag();
        self.sash_hovered = null;
        self.last_sash_click = null;
        if (self.header_press) |press| {
            if (!self.model.isVisible(press.id)) self.cancelHeaderDrag();
        }
        if (self.active_id == null or !self.model.isVisible(self.active_id.?)) {
            const visible = try self.model.visibleViews(self.allocator);
            defer self.allocator.free(visible);
            self.active_id = if (visible.len > 0) visible[0].id else null;
            if (self.active_id) |id| self.model.setActiveView(id);
            self.focused_header = null;
            self.focused_action = null;
        }
        self.updateBodyVisibility();
        self.updateFocusedBody();
        self.updateTitleArea();
    }

    pub fn updateTitleArea(self: *ViewPaneContainer) void {
        self.on_title_area_update.fire({}) catch {};
    }

    pub fn setContainerMenuAction(self: *ViewPaneContainer, action: ?views.TitleAction) void {
        self.container_menu_action = action;
        self.updateTitleArea();
    }

    fn updateBodyVisibility(self: *ViewPaneContainer) void {
        const merged = self.isMergedView();
        for (self.panes.items, 0..) |pane, index| {
            const view_visible = self.visible and self.model.isVisible(pane.id);
            const body_visible = view_visible and (merged or !self.model.isCollapsed(pane.id));
            const expanded = merged or !self.model.isCollapsed(pane.id);
            const previous = self.visibility.items[index];
            self.visibility.items[index].view = view_visible;
            self.visibility.items[index].body = body_visible;
            self.visibility.items[index].expanded = expanded;
            if (!view_visible or merged or !self.visibility.items[index].header_visible) if (self.headers.items[index].body.element) |element| element.remove();
            if (!body_visible) {
                if (previous.element) |element| element.remove();
            }
            if (previous.expanded != expanded) {
                if (pane.on_did_change_expansion_state) |callback| callback(pane.context, expanded);
                self.on_did_change_expansion_state.fire(.{ .id = pane.id, .expanded = expanded }) catch {};
                self.notifyPaneChange(pane, if (expanded) self.visibility.items[index].expanded_size else null);
            }
            if (previous.view != view_visible) if (pane.set_visible) |callback| callback(pane.context, view_visible);
            if (previous.body != body_visible) self.bodyVisibilityChanged(pane, body_visible);
        }
    }

    fn bodyVisibilityChanged(self: *ViewPaneContainer, pane: Pane, visible: bool) void {
        if (pane.set_body_visible) |callback| callback(pane.context, visible);
        self.on_did_change_view_visibility.fire(.{ .id = self.model.viewId(pane.id), .visible = visible }) catch {};
    }

    pub fn isBodyVisible(self: *const ViewPaneContainer, id: []const u8) bool {
        const index = self.paneIndex(id) orelse return false;
        return self.visibility.items[index].body;
    }

    pub fn setFixedHeader(self: *ViewPaneContainer, header: Pane) void {
        self.fixed_header = header;
        self.fixed_header_focused = true;
    }

    pub fn focusFixedHeader(self: *ViewPaneContainer, focused: bool) void {
        const header = self.fixed_header orelse return;
        if (self.fixed_header_focused == focused) return;
        if (!focused) if (header.set_focused) |callback| callback(header.context, false);
        self.fixed_header_focused = focused;
        self.updateFocusedBody();
        if (focused and self.focused) if (header.set_focused) |callback| callback(header.context, true);
    }

    pub fn setFocused(self: *ViewPaneContainer, focused: bool) void {
        const changed = self.focused != focused;
        self.focused = focused;
        if (changed) if (self.fixed_header) |header| {
            if (focused) self.fixed_header_focused = true;
            if (header.set_focused) |callback| callback(header.context, focused and self.fixed_header_focused);
        };
        self.updateFocusedBody();
    }

    fn bodyFocusChanged(self: *ViewPaneContainer, pane: Pane, focused: bool) void {
        if (pane.set_focused) |callback| callback(pane.context, focused);
        self.on_did_change_view_focus.fire(.{ .id = self.model.viewId(pane.id), .focused = focused }) catch {};
    }

    fn updateFocusedBody(self: *ViewPaneContainer) void {
        const next = if (self.focused and !self.fixed_header_focused and self.focused_header == null and self.active_id != null and self.model.isVisible(self.active_id.?) and (self.isMergedView() or !self.model.isCollapsed(self.active_id.?))) self.active_id else null;
        if (next == null and self.focused_body == null) return;
        if (next) |id| if (idEquals(self.focused_body, id)) return;
        if (self.focused_body) |id| if (self.paneIndex(id)) |index| {
            const pane = self.panes.items[index];
            self.bodyFocusChanged(pane, false);
        };
        self.focused_body = next;
        if (next) |id| if (self.paneIndex(id)) |index| {
            const pane = self.panes.items[index];
            self.bodyFocusChanged(pane, true);
        };
    }

    pub fn activeView(self: *const ViewPaneContainer) ?[]const u8 {
        return self.active_id;
    }

    pub fn setActive(self: *ViewPaneContainer, id: []const u8) void {
        if (!self.model.isVisible(id)) return;
        self.active_id = id;
        self.focusFixedHeader(false);
        self.focused_header = null;
        self.focused_action = null;
        self.model.setActiveView(id);
        self.updateFocusedBody();
    }

    /// The terminal counterpart of `ViewPaneContainer`'s single-view merge:
    /// the lone visible view drops its collapsible header.
    fn isMergedView(self: *const ViewPaneContainer) bool {
        if (!self.merge_view_with_container_when_single_view) return false;
        var count: usize = 0;
        for (self.model.views.items) |view| {
            if (view.in_container and view.available and view.visible) count += 1;
        }
        return count == 1;
    }

    fn effectivePaneMinimum(self: *const ViewPaneContainer, id: []const u8) usize {
        const index = self.paneIndex(id) orelse return 1;
        if (index >= self.visibility.items.len) return 1;
        return @max(self.visibility.items[index].minimum_body_size, 1);
    }

    fn effectivePaneMaximum(self: *const ViewPaneContainer, id: []const u8) usize {
        const index = self.paneIndex(id) orelse return std.math.maxInt(usize);
        if (index >= self.visibility.items.len) return std.math.maxInt(usize);
        return @max(self.visibility.items[index].maximum_body_size, self.effectivePaneMinimum(id));
    }

    fn effectivePaneHeaderVisible(self: *const ViewPaneContainer, id: []const u8) bool {
        const index = self.paneIndex(id) orelse return true;
        if (index >= self.visibility.items.len) return true;
        return self.visibility.items[index].header_visible;
    }

    fn paneHeaderSize(self: *const ViewPaneContainer, id: []const u8) usize {
        if (!self.effectivePaneHeaderVisible(id)) return 0;
        if (self.isMergedView() and self.model.isVisible(id)) return 0;
        return global_pane_header_size;
    }

    /// Upstream `Pane.minimumSize`: the effective header size plus the body
    /// minimum when the pane is expanded.
    pub fn getPaneMinimumSize(self: *const ViewPaneContainer, id: []const u8) ?usize {
        const index = self.paneIndex(id) orelse return null;
        if (index >= self.visibility.items.len) return null;
        const state = self.visibility.items[index];
        const header = self.paneHeaderSize(id);
        const expanded = !state.header_visible or state.expanded;
        return header +| if (expanded) state.minimum_body_size else 0;
    }

    /// Upstream `Pane.maximumSize`.
    pub fn getPaneMaximumSize(self: *const ViewPaneContainer, id: []const u8) ?usize {
        const index = self.paneIndex(id) orelse return null;
        if (index >= self.visibility.items.len) return null;
        const state = self.visibility.items[index];
        const header = self.paneHeaderSize(id);
        const expanded = !state.header_visible or state.expanded;
        return header +| if (expanded) state.maximum_body_size else 0;
    }

    fn notifyPaneChange(self: *ViewPaneContainer, pane: Pane, size: ?usize) void {
        if (pane.on_did_change) |callback| callback(pane.context, size);
        self.on_did_change.fire(.{ .id = pane.id, .size = size }) catch {};
    }

    pub fn getPaneMinimumBodySize(self: *const ViewPaneContainer, id: []const u8) ?usize {
        const index = self.paneIndex(id) orelse return null;
        if (index >= self.visibility.items.len) return null;
        return self.visibility.items[index].minimum_body_size;
    }

    pub fn getPaneMaximumBodySize(self: *const ViewPaneContainer, id: []const u8) ?usize {
        const index = self.paneIndex(id) orelse return null;
        if (index >= self.visibility.items.len) return null;
        return self.visibility.items[index].maximum_body_size;
    }

    pub fn isPaneHeaderVisible(self: *const ViewPaneContainer, id: []const u8) ?bool {
        const index = self.paneIndex(id) orelse return null;
        if (index >= self.visibility.items.len) return null;
        return self.visibility.items[index].header_visible;
    }

    /// Upstream `Pane.minimumBodySize = size`: mutate and fire `onDidChange`
    /// with `undefined` (unconditionally, as upstream's setter does).
    pub fn setPaneMinimumBodySize(self: *ViewPaneContainer, id: []const u8, size: usize) void {
        const index = self.paneIndex(id) orelse return;
        self.visibility.items[index].minimum_body_size = size;
        self.panes.items[index].minimum_body_size = size;
        self.notifyPaneChange(self.panes.items[index], null);
    }

    /// Upstream `Pane.maximumBodySize = size`.
    pub fn setPaneMaximumBodySize(self: *ViewPaneContainer, id: []const u8, size: usize) void {
        const index = self.paneIndex(id) orelse return;
        self.visibility.items[index].maximum_body_size = size;
        self.panes.items[index].maximum_body_size = size;
        self.notifyPaneChange(self.panes.items[index], null);
    }

    /// Upstream `Pane.headerVisible = visible`: no-op and no event when the
    /// value is unchanged, otherwise update the header surface and fire
    /// `onDidChange` with `undefined`.
    pub fn setPaneHeaderVisible(self: *ViewPaneContainer, id: []const u8, visible: bool) void {
        const index = self.paneIndex(id) orelse return;
        if (self.visibility.items[index].header_visible == visible) return;
        self.visibility.items[index].header_visible = visible;
        self.panes.items[index].header_visible = visible;
        if (!visible) if (self.headers.items[index].body.element) |element| element.remove();
        self.notifyPaneChange(self.panes.items[index], null);
    }

    /// Upstream `PaneView.getPaneSize`: the pane's size along the split axis,
    /// including its header. Terminal layouts only materialize visible panes,
    /// so an absent pane or one outside the current layout reports `null`
    /// (upstream's `-1` sentinel).
    pub fn getPaneSize(self: *const ViewPaneContainer, id: []const u8) ?usize {
        if (self.paneIndex(id) == null) return null;
        for (self.sections.items) |section| {
            if (!std.mem.eql(u8, section.id, id)) continue;
            if (self.orientation == .vertical) return section.header_rect.h.snap() + section.body_rect.h.snap();
            return section.body_rect.w.snap();
        }
        return null;
    }

    /// Upstream `PaneView.resizePane` / `SplitView.resizeView`: resize one
    /// pane and compensate with the other expanded panes. The terminal layout
    /// distributes rows by weight, so pin the current rows as weights before
    /// assigning the target's new share. A collapsed pane is fixed at its
    /// header height, and a pane outside the current layout is left alone.
    pub fn resizePane(self: *ViewPaneContainer, id: []const u8, size: usize) !void {
        const bounds = self.layout_bounds orelse return;
        if (self.paneIndex(id) == null) return;
        var target_index: ?usize = null;
        for (self.sections.items, 0..) |section, index| {
            if (std.mem.eql(u8, section.id, id)) {
                target_index = index;
                break;
            }
        }
        const target = target_index orelse return;
        if (target >= self.body_rows.items.len) return;
        if (self.body_rows.items[target] == 0 or self.sections.items[target].collapsed) return;
        var available: usize = 0;
        var others_total: usize = 0;
        var expanded_count: usize = 0;
        for (self.body_rows.items, 0..) |rows, index| {
            if (rows == 0 or self.sections.items[index].collapsed) continue;
            available += rows;
            expanded_count += 1;
            if (index != target) others_total += rows;
        }
        if (expanded_count <= 1 or available <= expanded_count) return;
        const header = if (self.orientation == .vertical) self.sections.items[target].header_rect.h.snap() else 0;
        const requested_body = if (size > header) size - header else 0;
        var other_minimum: usize = 0;
        for (self.sections.items, self.body_rows.items) |section, rows| {
            if (rows == 0 or section.collapsed or std.mem.eql(u8, section.id, id)) continue;
            other_minimum += self.effectivePaneMinimum(section.id);
        }
        if (other_minimum >= available) return;
        const maximum = @min(available - other_minimum, self.effectivePaneMaximum(id));
        const minimum = @min(self.effectivePaneMinimum(id), maximum);
        const target_body = std.math.clamp(requested_body, minimum, maximum);
        if (target_body == self.body_rows.items[target]) return;
        const target_weight = @as(f64, @floatFromInt(others_total)) * @as(f64, @floatFromInt(target_body)) / @as(f64, @floatFromInt(available - target_body));
        for (self.sections.items, self.body_rows.items) |section, rows| {
            if (rows == 0 or section.collapsed) continue;
            const weight: f64 = if (std.mem.eql(u8, section.id, id)) target_weight else @floatFromInt(rows);
            self.model.setSize(section.id, weight);
        }
        try self.layout(bounds);
    }

    /// Upstream `ViewPaneContainer.movePane` / `PaneView.movePane`: insert
    /// `from` at `to`'s current position. The descriptor model owns order, so
    /// this is the programmatic equivalent of a completed header drag.
    pub fn movePane(self: *ViewPaneContainer, from: []const u8, to: []const u8) void {
        const visible = self.model.visibleViews(self.allocator) catch return;
        defer self.allocator.free(visible);
        var from_index: ?usize = null;
        var to_index: ?usize = null;
        for (visible, 0..) |view, index| {
            if (std.mem.eql(u8, view.id, from)) from_index = index;
            if (std.mem.eql(u8, view.id, to)) to_index = index;
        }
        const from_slot = from_index orelse return;
        const to_slot = to_index orelse return;
        if (from_slot == to_slot) return;
        self.model.move(from, to, if (from_slot < to_slot) .after else .before);
    }

    /// Upstream `ViewPaneContainer.setBoundarySashes` / `PaneView.setBoundarySashes`.
    /// The terminal layout owns its pane separators and has no SplitView
    /// orthogonal sash nodes; retain the hook payload for the owner.
    pub fn setBoundarySashes(self: *ViewPaneContainer, sashes: sash_ui.IBoundarySashes) void {
        self.boundary_sashes = sashes;
    }

    /// Upstream `PaneView.flipOrientation`: toggle the split axis and lay the
    /// panes out at the supplied new dimensions. Relative pane weights carry
    /// across the axis change, like SplitView's proportional resize.
    pub fn flipOrientation(self: *ViewPaneContainer, height: usize, width: usize) !void {
        self.orientation = if (self.orientation == .vertical) .horizontal else .vertical;
        const origin = self.layout_bounds;
        const bounds = ui.Rect.fromFloats(
            if (origin) |rect| rect.floatX() else 0.0,
            if (origin) |rect| rect.floatY() else 0.0,
            @floatFromInt(width),
            @floatFromInt(height),
        );
        try self.layout(bounds);
    }

    /// Recomputes section rectangles for the container content area.
    pub fn layout(self: *ViewPaneContainer, bounds: ui.Rect) !void {
        self.layout_bounds = bounds;
        var content = bounds;
        self.fixed_header_rect = .{};
        if (self.fixed_header != null and content.floatH() > 0) {
            self.fixed_header_rect = ui.Rect.fromFloats(content.floatX(), content.floatY(), content.floatW(), 1);
            content.y = content.y.add(ui.LayoutUnit.one);
            content.h = content.h.sub(ui.LayoutUnit.one);
        }
        self.sections.clearRetainingCapacity();
        self.sashes.clearRetainingCapacity();
        const visible = try self.model.visibleViews(self.allocator);
        defer self.allocator.free(visible);
        if (visible.len == 0) return;

        const vertical = self.orientation == .vertical;
        const height = content.h.snap();
        const width = content.w.snap();
        if (width == 0 or height == 0) return;
        const split_size = if (vertical) height else width;
        if (visible.len == 1 and self.merge_view_with_container_when_single_view) {
            try self.sections.append(self.allocator, .{
                .id = visible[0].id,
                .header_rect = ui.Rect.fromFloats(content.floatX(), content.floatY(), content.floatW(), 0),
                .body_rect = content,
                .collapsed = false,
                .merged = true,
            });
            if (self.paneIndex(visible[0].id)) |pane_index| self.visibility.items[pane_index].expanded_size = split_size;
            if (!idEquals(self.active_id, visible[0].id)) {
                self.active_id = visible[0].id;
                self.updateFocusedBody();
            }
            return;
        }

        var first_expanded: ?usize = null;
        var last_expanded: ?usize = null;
        var expanded_count: usize = 0;
        var header_total: usize = 0;
        for (visible, 0..) |descriptor, index| {
            if (self.effectivePaneHeaderVisible(descriptor.id)) header_total = header_total +| global_pane_header_size;
            if (descriptor.collapsed and visible.len > 1) continue;
            if (first_expanded == null) first_expanded = index;
            last_expanded = index;
            expanded_count += 1;
        }
        const max_sashes = (last_expanded orelse 0) - (first_expanded orelse 0);
        if (vertical) {
            const sash_rows = @min(max_sashes, height -| (header_total +| expanded_count));
            const available = height -| (header_total + sash_rows);
            try self.allocateBodyMeasure(visible, available, false);

            var cursor = content.y.snap();
            var headers_left = @min(header_total, height);
            var preceding_body: ?usize = null;
            for (visible, 0..) |descriptor, index| {
                if (preceding_body != null and index <= (last_expanded orelse 0) and self.sashes.items.len < sash_rows) {
                    var following_body = index;
                    while (self.body_rows.items[following_body] == 0) : (following_body += 1) {}
                    try self.sashes.append(self.allocator, .{
                        .rect = ui.Rect.fromFloats(content.floatX(), @floatFromInt(cursor), content.floatW(), 1),
                        .first = preceding_body.?,
                        .second = following_body,
                    });
                    cursor += 1;
                }
                const header_h: usize = if (self.effectivePaneHeaderVisible(descriptor.id)) @min(global_pane_header_size, headers_left) else 0;
                headers_left -|= header_h;
                const header_rect: ui.Rect = ui.Rect.fromFloats(content.floatX(), @floatFromInt(cursor), content.floatW(), @floatFromInt(header_h));
                cursor += header_h;
                const body_h = self.body_rows.items[index];
                const body_rect: ui.Rect = ui.Rect.fromFloats(content.floatX(), @floatFromInt(cursor), content.floatW(), @floatFromInt(body_h));
                cursor += body_h;
                if (body_h > 0) preceding_body = index;
                if (!(descriptor.collapsed and visible.len > 1)) {
                    if (self.paneIndex(descriptor.id)) |pane_index| self.visibility.items[pane_index].expanded_size = header_h + body_h;
                }
                try self.sections.append(self.allocator, .{
                    .id = descriptor.id,
                    .header_rect = header_rect,
                    .body_rect = body_rect,
                    .collapsed = descriptor.collapsed and visible.len > 1,
                    .merged = false,
                });
            }
        } else {
            const sash_columns = @min(visible.len -| 1, width -| visible.len);
            const available = width -| sash_columns;
            try self.allocateBodyMeasure(visible, available, true);
            try self.layoutHorizontal(content, visible, sash_columns);
        }
        if (self.active_id == null or !self.model.isVisible(self.active_id.?)) self.setActive(visible[0].id);
    }

    /// Horizontal orientation arranges panes as columns. The pane header stays
    /// a one-row strip spanning its column, matching Pane.layout's use of the
    /// orthogonal size minus its header.
    fn layoutHorizontal(self: *ViewPaneContainer, content: ui.Rect, visible: []const model_mod.ViewDescriptor, sash_columns: usize) !void {
        const content_height = content.h.snap();
        var cursor = content.x.snap();
        for (visible, 0..) |descriptor, index| {
            if (index > 0 and self.sashes.items.len < sash_columns) {
                try self.sashes.append(self.allocator, .{
                    .rect = ui.Rect.fromFloats(@floatFromInt(cursor), content.floatY(), 1, content.floatH()),
                    .first = index - 1,
                    .second = index,
                });
                cursor += 1;
            }
            const column_width = self.body_rows.items[index];
            const collapsed = descriptor.collapsed and visible.len > 1;
            const header_h: usize = if (self.effectivePaneHeaderVisible(descriptor.id)) @min(global_pane_header_size, content_height) else 0;
            const header_rect = ui.Rect.fromFloats(@floatFromInt(cursor), content.floatY(), @floatFromInt(column_width), @floatFromInt(header_h));
            const body_height = if (collapsed) 0 else content_height -| header_h;
            const body_top: f64 = content.floatY() + @as(f64, @floatFromInt(header_h));
            const body_rect = ui.Rect.fromFloats(@floatFromInt(cursor), body_top, @floatFromInt(column_width), @floatFromInt(body_height));
            cursor += column_width;
            if (!collapsed) {
                if (self.paneIndex(descriptor.id)) |pane_index| self.visibility.items[pane_index].expanded_size = column_width;
            }
            try self.sections.append(self.allocator, .{
                .id = descriptor.id,
                .header_rect = header_rect,
                .body_rect = body_rect,
                .collapsed = collapsed,
                .merged = false,
            });
        }
    }

    fn paneWeight(descriptor: model_mod.ViewDescriptor) f64 {
        return descriptor.size orelse @floatFromInt(@max(descriptor.weight, 1));
    }

    fn paneMeasureActive(descriptor: model_mod.ViewDescriptor, horizontal: bool, multi: bool) bool {
        return horizontal or !(descriptor.collapsed and multi);
    }

    fn paneMeasureMinimum(self: *const ViewPaneContainer, descriptor: model_mod.ViewDescriptor, horizontal: bool, multi: bool) usize {
        if (horizontal and multi and descriptor.collapsed) return 1;
        return self.effectivePaneMinimum(descriptor.id);
    }

    fn paneMeasureMaximum(self: *const ViewPaneContainer, descriptor: model_mod.ViewDescriptor, horizontal: bool, multi: bool) usize {
        if (horizontal and multi and descriptor.collapsed) return 1;
        return self.effectivePaneMaximum(descriptor.id);
    }

    /// Allocates the split-axis body measure for every visible descriptor.
    /// Vertical measures are body rows after headers/sashes; horizontal
    /// measures are column widths, where collapsed panes get a header column.
    fn allocateBodyMeasure(self: *ViewPaneContainer, visible: []const model_mod.ViewDescriptor, available: usize, horizontal: bool) !void {
        const multi = visible.len > 1;
        try self.body_rows.resize(self.allocator, visible.len);
        @memset(self.body_rows.items, 0);
        var total_weight: f64 = 0;
        var active_count: usize = 0;
        var minimum_total: usize = 0;
        var constrained = false;
        for (visible) |descriptor| {
            if (!paneMeasureActive(descriptor, horizontal, multi)) continue;
            active_count += 1;
            total_weight += paneWeight(descriptor);
            const minimum = paneMeasureMinimum(self, descriptor, horizontal, multi);
            const maximum = paneMeasureMaximum(self, descriptor, horizontal, multi);
            minimum_total += minimum;
            if (minimum != 1 or maximum != std.math.maxInt(usize)) constrained = true;
        }
        if (active_count == 0) return;
        var remaining = available;
        if (!constrained or minimum_total > available) {
            var remaining_panes = active_count;
            var distributed: f64 = 0;
            for (visible, 0..) |descriptor, index| {
                if (!paneMeasureActive(descriptor, horizontal, multi)) continue;
                remaining_panes -= 1;
                if (remaining == 0) break;
                distributed += @as(f64, @floatFromInt(available)) * paneWeight(descriptor) / total_weight;
                const target = ui.cell.snap(distributed) -| (available - remaining);
                const maximum = remaining - @min(remaining - 1, remaining_panes);
                const size = if (remaining_panes == 0) remaining else std.math.clamp(target, 1, maximum);
                self.body_rows.items[index] = size;
                remaining -= size;
            }
        } else {
            const fixed = try self.allocator.alloc(bool, visible.len);
            defer self.allocator.free(fixed);
            @memset(fixed, false);
            const fractions = try self.allocator.alloc(f64, visible.len);
            defer self.allocator.free(fractions);
            remaining = available;
            while (true) {
                var active_weight: f64 = 0;
                var active_remaining: usize = 0;
                for (visible, 0..) |descriptor, index| {
                    if (!paneMeasureActive(descriptor, horizontal, multi) or fixed[index]) continue;
                    active_remaining += 1;
                    active_weight += paneWeight(descriptor);
                }
                if (active_remaining == 0) break;
                var changed = false;
                for (visible, 0..) |descriptor, index| {
                    if (!paneMeasureActive(descriptor, horizontal, multi) or fixed[index]) continue;
                    const ideal = @as(f64, @floatFromInt(remaining)) * paneWeight(descriptor) / active_weight;
                    const minimum = paneMeasureMinimum(self, descriptor, horizontal, multi);
                    if (ideal < @as(f64, @floatFromInt(minimum))) {
                        self.body_rows.items[index] = minimum;
                        remaining -= minimum;
                        fixed[index] = true;
                        changed = true;
                    }
                }
                if (changed) continue;
                for (visible, 0..) |descriptor, index| {
                    if (!paneMeasureActive(descriptor, horizontal, multi) or fixed[index]) continue;
                    const ideal = @as(f64, @floatFromInt(remaining)) * paneWeight(descriptor) / active_weight;
                    const maximum = paneMeasureMaximum(self, descriptor, horizontal, multi);
                    if (ideal > @as(f64, @floatFromInt(maximum))) {
                        self.body_rows.items[index] = maximum;
                        remaining -= maximum;
                        fixed[index] = true;
                        changed = true;
                    }
                }
                if (changed) continue;
                var floor_total: usize = 0;
                for (visible, 0..) |descriptor, index| {
                    if (!paneMeasureActive(descriptor, horizontal, multi) or fixed[index]) continue;
                    const quota = @as(f64, @floatFromInt(remaining)) * paneWeight(descriptor) / active_weight;
                    const base: usize = @intFromFloat(@floor(quota));
                    self.body_rows.items[index] = base;
                    fractions[index] = quota - @as(f64, @floatFromInt(base));
                    floor_total += base;
                }
                var leftover = remaining - floor_total;
                while (leftover > 0) {
                    var pick: ?usize = null;
                    var best_fraction: f64 = -1;
                    for (visible, 0..) |descriptor, index| {
                        if (!paneMeasureActive(descriptor, horizontal, multi) or fixed[index]) continue;
                        if (self.body_rows.items[index] >= paneMeasureMaximum(self, descriptor, horizontal, multi)) continue;
                        if (fractions[index] > best_fraction) {
                            best_fraction = fractions[index];
                            pick = index;
                        }
                    }
                    const chosen = pick orelse break;
                    self.body_rows.items[chosen] += 1;
                    fractions[chosen] = -1;
                    leftover -= 1;
                }
                break;
            }
        }
    }

    fn sashAt(self: *const ViewPaneContainer, x: usize, y: usize) ?usize {
        for (self.sashes.items, 0..) |sash, index| {
            const left = sash.rect.x.snap();
            const top = sash.rect.y.snap();
            if (x >= left and x < left + sash.rect.w.snap() and y >= top and y < top + sash.rect.h.snap()) return index;
        }
        return null;
    }

    fn sashOrientationClass(self: *const ViewPaneContainer) sash_css.Class {
        return if (self.orientation == .vertical) .horizontal else .vertical;
    }

    fn sashCoordinate(self: *const ViewPaneContainer, event: *const ui.MouseEvent) usize {
        return if (self.orientation == .vertical) event.y else event.x;
    }

    pub fn cancelSashDrag(self: *ViewPaneContainer) void {
        if (self.sash_events) |events| events.dispose();
        self.sash_events = null;
        self.sash_dragging = null;
    }

    pub fn handleSashMouse(self: *ViewPaneContainer, event: *const ui.MouseEvent) bool {
        if (event.kind == .wheel) return false;
        // Layout-only clients have no document. Mounted panes always start
        // drags from a sash element and continue on the document root.
        const layer = self.sash_body.element orelse return self.onSashMouse(event, self.sashAt(event.x, event.y));
        const doc = layer.ownerDocument();
        var mouse = event.*;
        if (self.sash_events != null) {
            if (event.kind == .click) mouse.kind = .up;
            if (mouse.kind == .move or mouse.kind == .up) doc.dispatchMouse(layer, &mouse);
            return true;
        }
        self.sash_hovered = null;
        const window = doc.defaultView() orelse return false;
        const target = (window.elementFromPoint(event.x, event.y) catch return false) orelse return false;
        if (!layer.contains(target)) return false;
        doc.dispatchMouse(target, &mouse);
        return mouse.default_prevented;
    }

    fn onMouseLeave(context: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(context.?));
        self.clearHover();
        self.sash_hovered = null;
    }

    fn onSashTarget(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(context.?));
        const node = event.current_target orelse return;
        const index = std.fmt.parseInt(usize, node.getAttribute("data-sash") orelse return, 10) catch return;
        if (index >= self.sashes.items.len or !self.onSashMouse(event, index)) return;
        if (event.kind == .move) self.clearHover();
        if (node.ownerDocument().defaultView()) |window| window.pointer = self.sashPointer() orelse .default;
        if (self.sash_dragging != null and self.sash_events == null) {
            self.sash_events = MouseEventFactory.init(node, self, onSashDrag) catch {
                self.cancelSashDrag();
                return;
            };
        }
        event.preventDefault();
        event.stopPropagation();
    }

    fn onSashDrag(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(context.?));
        if (event.kind == .cancel) {
            self.cancelSashDrag();
            self.sash_hovered = null;
            event.stopPropagation();
            return;
        }
        _ = self.onSashMouse(event, self.sashAt(event.x, event.y));
        if (event.current_target.?.ownerDocument().defaultView()) |window| {
            if (event.kind == .up) _ = window.updateHoverAt(event.x, event.y) catch false;
            window.pointer = self.sashPointer() orelse .default;
        }
        event.stopPropagation();
    }

    fn onSashMouse(self: *ViewPaneContainer, event: *const ui.MouseEvent, hovered: ?usize) bool {
        self.sash_hovered = if (hovered) |index| if (index < self.sashes.items.len and self.sashState(index) != .disabled) index else null else null;
        if (self.sash_dragging) |drag| {
            if (drag.index >= self.sashes.items.len) {
                self.cancelSashDrag();
                return false;
            }
            if (event.kind == .move or event.kind == .up or event.kind == .click) {
                const sash = self.sashes.items[drag.index];
                const coordinate = self.sashCoordinate(event);
                const sizes = drag.state.onSashChange(coordinate, drag.views);
                if (coordinate != drag.state.start or self.body_rows.items[sash.first] != sizes[0]) {
                    self.storeSizes(sash, sizes);
                    self.last_sash_click = null;
                }
                if (event.kind != .move) self.cancelSashDrag();
            }
            return true;
        }
        const index = self.sash_hovered orelse return false;
        if (self.sashState(index) == .disabled) return false;
        if (event.kind != .down or event.button != .left) return true;
        const sash = self.sashes.items[index];
        const first = self.body_rows.items[sash.first];
        const second = self.body_rows.items[sash.second];
        const total = first + second;
        const now = time_compat.milliTimestamp(self.io);
        if (self.last_sash_click) |last| {
            if (last.index == index and now - last.time < 300) {
                const bounds = self.sashViewSizes(sash);
                var first_size = (total + 1) / 2;
                const lower = @max(bounds[0].minimum, total -| bounds[1].maximum);
                const upper = @min(bounds[0].maximum, total -| bounds[1].minimum);
                if (lower <= upper) first_size = std.math.clamp(first_size, lower, upper);
                self.storeSizes(sash, .{ first_size, total - first_size });
                self.last_sash_click = null;
                return true;
            }
        }
        self.last_sash_click = .{ .index = index, .time = now };
        const sizes = self.sashViewSizes(sash);
        self.sash_dragging = .{ .index = index, .state = split_view.SashDragState.onSashStart(self.sashCoordinate(event), sizes), .views = sizes };
        return true;
    }

    fn sashViewSizes(self: *const ViewPaneContainer, sash: Sash) [2]split_view.ViewSize {
        const first = self.body_rows.items[sash.first];
        const second = self.body_rows.items[sash.second];
        const total = first + second;
        const first_collapsed = self.sections.items[sash.first].collapsed;
        const second_collapsed = self.sections.items[sash.second].collapsed;
        const first_min = if (first_collapsed) first else @min(self.effectivePaneMinimum(self.sections.items[sash.first].id), total);
        const second_min = if (second_collapsed) second else @min(self.effectivePaneMinimum(self.sections.items[sash.second].id), total);
        const first_max = if (first_collapsed) first else @max(first_min, @min(self.effectivePaneMaximum(self.sections.items[sash.first].id), total -| second_min));
        const second_max = if (second_collapsed) second else @max(second_min, @min(self.effectivePaneMaximum(self.sections.items[sash.second].id), total -| first_min));
        return .{
            .{ .size = first, .minimum = first_min, .maximum = first_max },
            .{ .size = second, .minimum = second_min, .maximum = second_max },
        };
    }

    fn sashState(self: *const ViewPaneContainer, index: usize) sash_ui.SashState {
        const sash = self.sashes.items[index];
        return split_view.sashState(self.sashViewSizes(sash));
    }

    /// Pointer shape for the hovered or dragged pane divider.
    pub fn sashPointer(self: *const ViewPaneContainer) ?ui.Pointer {
        const index = if (self.sash_dragging) |drag| drag.index else self.sash_hovered orelse return null;
        if (index >= self.sashes.items.len) return null;
        return sash_ui.pointerFor(self.sashOrientationClass(), self.sashState(index));
    }

    fn storeSizes(self: *ViewPaneContainer, sash: Sash, sizes: [2]usize) void {
        var total_rows: usize = 0;
        var total_weight: f64 = 0;
        for (self.sections.items, self.body_rows.items) |section, body_h| {
            if (body_h == 0) continue;
            total_rows += body_h;
            for (self.model.views.items) |descriptor| {
                if (std.mem.eql(u8, descriptor.id, section.id)) {
                    total_weight += paneWeight(descriptor);
                    break;
                }
            }
        }
        self.body_rows.items[sash.first] = sizes[0];
        self.body_rows.items[sash.second] = sizes[1];
        for (self.sections.items, self.body_rows.items) |section, body_h| {
            if (body_h > 0) self.model.setSize(section.id, total_weight * @as(f64, @floatFromInt(body_h)) / @as(f64, @floatFromInt(total_rows)));
        }
    }

    fn mountBody(self: *ViewPaneContainer, slot: *?*ui.Node, parent: *ui.Node, rect: ui.Rect, content: ui.Rect) !*ui.Node {
        const element = slot.* orelse blk: {
            const node = try parent.ownerDocument().createElement(.div);
            try node.addEventListener(.{
                .context = self,
                .focus_in = onBodyFocus,
                .mouse_down = onBodyMouse,
                .mouse_move = onBodyMouse,
                .mouse_up = onBodyMouse,
                .click = onBodyMouse,
                .dblclick = onBodyMouse,
                .wheel = onBodyMouse,
            });
            slot.* = node.retain();
            break :blk node;
        };
        if (element.parent != parent) _ = try parent.appendChild(element);
        const style = ui.Style{
            .position = .absolute,
            .left = .{ .cells = @floatCast(rect.floatX() - content.floatX()) },
            .top = .{ .cells = @floatCast(rect.floatY() - content.floatY()) },
            .width = .{ .cells = @floatCast(rect.floatW()) },
            .height = .{ .cells = @floatCast(rect.floatH()) },
            .overflow = .hidden,
        };
        if (!std.meta.eql(element.style(), style)) try element.setStyle(style);
        return element;
    }

    pub fn bodyForTarget(self: *const ViewPaneContainer, target: ?*ui.Node) ?[]const u8 {
        const node = target orelse return null;
        if (self.fixed_header_element) |header| if (header.contains(node)) return self.fixed_header.?.id;
        for (self.visibility.items, self.panes.items) |state, pane| {
            if (state.element) |body| if (body.contains(node)) return pane.id;
        }
        return null;
    }

    fn onBodyFocus(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(context.?));
        if (event.current_target == self.fixed_header_element) {
            self.focusFixedHeader(true);
        } else if (self.bodyForTarget(event.current_target)) |id| {
            self.setActive(id);
        }
    }

    fn onBodyMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(context.?));
        const id = self.bodyForTarget(event.current_target) orelse return;
        if (event.kind == .move) self.enterPane(id);
        if (event.kind == .down and event.button == .left) {
            // Give the pressed view keyboard focus before its handler can
            // open an editor or focus an input. Keep a focused descendant
            // when the press is inside it.
            const body = event.current_target orelse return;
            const focused = body.ownerDocument().focusedElement();
            if (focused == null or !body.contains(focused) or !focused.?.contains(event.target)) {
                if (!body.isFocusableFlag()) {
                    body.setFocusable(true);
                    body.setTabIndex(-1) catch return;
                }
                _ = body.focus();
            }
        }
        const handled = self.handleBodyMouse(id, event) catch false;
        if (event.kind == .move) {
            const window = event.current_target.?.ownerDocument().defaultView() orelse return;
            if (event.current_target == self.fixed_header_element) {
                window.pointer = .text;
            } else if (self.paneIndex(id)) |index| {
                const pane = self.panes.items[index];
                if (pane.pointer_at) |pointer| window.pointer = pointer(pane.context, event, self.bodyRect(id) orelse return);
            }
        }
        if (handled) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn render(
        self: *ViewPaneContainer,
        content: ui.Rect,
        focused: bool,
        palette: ?*const theme_colors_mod.ThemeColors,
    ) !void {
        try self.layout(content);
        const background = if (palette) |theme| theme.color(if (self.location == .panel) "panel.background" else "sideBar.background", .{ 30, 30, 33 }) else ui.Color{ .r = 30, .g = 30, .b = 33 };
        if (self.element) |element| {
            const parent = element.parent orelse return;
            if (parent.ownerDocument().defaultView()) |window| try window.ensureLayout();
            const bounds = parent.boundingRect();
            const style = ui.Style{
                .position = .absolute,
                .left = .{ .cells = @floatCast(content.floatX() - bounds.floatX()) },
                .top = .{ .cells = @floatCast(content.floatY() - bounds.floatY()) },
                .width = .{ .cells = @floatCast(content.floatW()) },
                .height = .{ .cells = @floatCast(content.floatH()) },
                .overflow = .hidden,
                .background = background,
            };
            if (!std.meta.eql(element.style(), style)) try element.setStyle(style);
        }
        if (self.fixed_header) |header| {
            if (self.fixed_header_rect.floatH() > 0) {
                if (header.mount) |mount| if (self.element) |element| {
                    const body = try self.mountBody(&self.fixed_header_element, element, self.fixed_header_rect, content);
                    try mount(header.context, body);
                };
                try header.render_body(header.context, self.fixed_header_rect, focused and self.fixed_header_focused);
            }
        }
        for (self.sections.items) |section| {
            const index = self.paneIndex(section.id) orelse continue;
            const pane = self.panes.items[index];
            const pane_focused = focused and !self.fixed_header_focused and idEquals(self.active_id, section.id);
            const header_focused = focused and idEquals(self.focused_header, section.id);
            if (section.header_rect.floatH() > 0) {
                const header = &self.headers.items[index];
                header.collapsed = section.collapsed;
                const show = pane.show_actions.visible(!section.collapsed, idEquals(self.hovered_pane, section.id), pane_focused, self.always_show_header_actions);
                header.setActions(if (show) pane.title_actions(pane.context) else &.{});
                header.focused_action = if (header_focused) self.focused_action else null;
                header.native_outline = self.native_outline;
                try header.render(self.element orelse return error.ViewNotMounted, section.header_rect, palette, header_focused and self.focused_action == null);
            }
            if (section.body_rect.floatH() > 0) {
                if (pane.mount) |mount| {
                    if (self.element) |parent| {
                        const state = &self.visibility.items[index];
                        const element = try self.mountBody(&state.element, parent, section.body_rect, content);
                        try mount(pane.context, element);
                    }
                }
                if (pane.set_icon_presenter) |setIcons| setIcons(pane.context, if (palette) |colors| colors.icons else null);
                try pane.render_body(pane.context, section.body_rect, pane_focused and !header_focused);
            }
        }
        if (self.element) |parent| {
            try self.sash_body.mount(parent);
            const layer = try self.sash_body.layout(content.x.snap(), content.y.snap(), content.w.snap(), content.h.snap(), null);
            layer.setPointerEvents(false);
            try self.renderSashes(layer, palette, background);
            try self.renderDropOverlay(layer, content, palette);
        }
    }

    /// Reconciles the retained sash nodes with the current inter-pane dividers.
    fn renderSashes(
        self: *ViewPaneContainer,
        layer: *ui.Node,
        palette: ?*const theme_colors_mod.ThemeColors,
        background: ui.Color,
    ) !void {
        while (self.sash_nodes.items.len > self.sashes.items.len) {
            const node = self.sash_nodes.pop().?;
            node.remove();
        }
        while (self.sash_nodes.items.len < self.sashes.items.len) {
            const doc = layer.ownerDocument();
            const node = try doc.createElement(.div);
            try node.setAttribute("role", "separator");
            try node.addClass(sash_css.Class.sash);
            try node.addClass(self.sashOrientationClass());
            try node.addEventListener(.{
                .context = self,
                .mouse_down = onSashTarget,
                .mouse_move = onSashTarget,
                .mouse_leave = onMouseLeave,
                .mouse_up = onSashTarget,
            });
            _ = try layer.appendChild(node);
            try self.sash_nodes.append(self.allocator, node);
        }
        for (self.sashes.items, 0..) |divider, index| {
            const sash = divider.rect;
            const state = self.sashState(index);
            const dragging = if (self.sash_dragging) |drag| drag.index == index else false;
            if (state == .disabled and !dragging and self.sash_hovered == index) self.sash_hovered = null;
            const active = dragging or (state != .disabled and self.sash_hovered == index);
            var classes: [3]sash_css.Class = undefined;
            const desired = sash_ui.classesFor(self.sashOrientationClass(), state, &classes);
            const node = self.sash_nodes.items[index];
            const current = node.classList();
            var same = current.len == desired.len;
            if (same) {
                for (desired, current) |want, have| {
                    if (@backingInt(want) != have) {
                        same = false;
                        break;
                    }
                }
            }
            if (!same) try node.setClasses(desired);
            const fallback = if (active) ui.Color{ .r = 0, .g = 127, .b = 212 } else ui.Color{ .r = 62, .g = 62, .b = 66 };
            const color = if (palette) |colors| colors.colorOr(if (active) "sash.hoverBorder" else "sideBarSectionHeader.border", fallback) else fallback;
            try self.renderSash(index, node, sash, color, background);
        }
    }

    /// Appends a drop preview node once and reuses it while a header drag is
    /// active; the node is hidden rather than removed after leaving a target.
    fn renderDropOverlay(
        self: *ViewPaneContainer,
        layer: *ui.Node,
        content: ui.Rect,
        palette: ?*const theme_colors_mod.ThemeColors,
    ) !void {
        var visible = false;
        if (self.drop_target) |target| {
            for (self.sections.items) |section| {
                if (!std.mem.eql(u8, section.id, target.id)) continue;
                const rect = target.previewRect(section, self.orientation);
                const decoration = dropDecoration(palette);
                const overlay = self.drop_overlay orelse blk: {
                    const node = try layer.ownerDocument().createElement(.div);
                    self.drop_overlay = node;
                    break :blk node;
                };
                _ = try layer.appendChild(overlay);
                overlay.setPointerEvents(false);
                try overlay.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatCast(rect.floatX() - content.floatX()) },
                    .top = .{ .cells = @floatCast(rect.floatY() - content.floatY()) },
                    .width = .{ .cells = @floatCast(rect.floatW()) },
                    .height = .{ .cells = @floatCast(rect.floatH()) },
                });
                try overlay.setDecoration(decoration);
                visible = true;
                break;
            }
        }
        if (!visible) {
            if (self.drop_overlay) |overlay| try overlay.setStyle(.{ .display = .none });
        }
    }

    /// Updates a retained one-row divider between adjacent panes.
    fn renderSash(self: *ViewPaneContainer, sash_index: usize, root: *ui.Node, sash: ui.Rect, color: ui.Color, background: ui.Color) !void {
        const parent = self.sash_body.element orelse return error.ViewNotMounted;
        const doc = parent.ownerDocument();
        const origin = parent.boundingRect();
        var buf: [32]u8 = undefined;
        try root.setAttribute("data-sash", try std.fmt.bufPrint(&buf, "{d}", .{sash_index}));
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(sash.x.snap() -| origin.x.snap()) },
            .top = .{ .cells = @floatFromInt(sash.y.snap() -| origin.y.snap()) },
            .width = .{ .cells = @floatFromInt(sash.w.snap()) },
            .height = .{ .cells = @floatFromInt(sash.h.snap()) },
        });
        // Only the visible stroke is inset. The hit area spans the split.
        const vertical_divider = self.orientation == .horizontal;
        const length = if (vertical_divider) sash.h.snap() -| 2 else sash.w.snap() -| 2;
        if (length == 0) {
            if (root.firstChild()) |span| try span.setStyle(.{ .display = .none });
            return;
        }
        const span = root.firstChild() orelse blk: {
            const created = try doc.createElement(.span);
            _ = try root.appendChild(created);
            break :blk created;
        };
        if (vertical_divider) {
            try span.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 1 },
                .width = .{ .cells = 1 },
                .height = .{ .cells = @floatFromInt(length) },
                .background = background,
                .white_space = .pre,
                .overflow = .hidden,
            });
        } else {
            try span.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 1 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(length) },
                .height = .{ .cells = 1 },
                .background = background,
                .white_space = .pre,
                .overflow = .hidden,
            });
        }
        const glyph = if (vertical_divider) "│" else "─";
        const line = try self.allocator.alloc(u8, length * glyph.len);
        defer self.allocator.free(line);
        for (0..length) |index| @memcpy(line[index * glyph.len ..][0..glyph.len], glyph[0..]);
        const text = span.firstChild() orelse blk: {
            const created = try doc.createText("");
            _ = try span.appendChild(created);
            break :blk created;
        };
        try text.setTextContent(line);
        try text.setStyle(.{ .color = color });
    }

    pub fn dropDecoration(palette: ?*const theme_colors_mod.ThemeColors) ui.dom.Decoration {
        const theme = if (palette) |colors| colors.theme.theme_type else .DARK;
        const raw = if (palette) |colors| colors.rawColor("sideBar.dropBackground") orelse colors.rawColor("editorGroup.dropBackground") else null;
        const color: ui.Color = if (raw) |custom| .{ .r = custom.r, .g = custom.g, .b = custom.b } else switch (theme) {
            .LIGHT => .{ .r = 0x26, .g = 0x77, .b = 0xcb },
            .HIGH_CONTRAST_LIGHT => .{ .r = 0x0f, .g = 0x4a, .b = 0x85 },
            .HIGH_CONTRAST_DARK => .{ .r = 0xf3, .g = 0x85, .b = 0x18 },
            .DARK => .{ .r = 0x53, .g = 0x59, .b = 0x5d },
        };
        const alpha: f32 = if (raw) |custom| custom.a else switch (theme) {
            .LIGHT => 0.18,
            .HIGH_CONTRAST_DARK => 0.32,
            else => 0.5,
        };
        return .{ .tint = .{ .color = color, .alpha = alpha, .background = if (palette) |colors| colors.background else .{ .r = 30, .g = 30, .b = 33 }, .foreground = if (palette) |colors| colors.foreground else .{
            .r = 204,
            .g = 204,
            .b = 204,
        } } };
    }

    fn paneIndex(self: *const ViewPaneContainer, id: []const u8) ?usize {
        for (self.panes.items, 0..) |pane, index| {
            if (std.mem.eql(u8, pane.id, id)) return index;
        }
        return null;
    }

    /// Screen-space bounds of the rendered toolbar button for keyboard invocation.
    pub fn titleActionRect(self: *const ViewPaneContainer, id: []const u8) ?ui.Rect {
        for (self.sections.items) |section| {
            if (section.header_rect.floatH() == 0) continue;
            const index = self.paneIndex(section.id) orelse continue;
            const header = &self.headers.items[index];
            for (header.nodes.items) |entry| {
                if (entry.toggle or !std.mem.eql(u8, entry.id, id)) continue;
                const visible = section.header_rect.intersect(entry.node.boundingRect());
                if (visible.w.raw > 0) return visible;
            }
        }
        return null;
    }

    pub fn hitTest(self: *ViewPaneContainer, content: ui.Rect, x: usize, y: usize) ?Hit {
        _ = content;
        if (self.fixed_header) |header| {
            const rect = self.fixed_header_rect;
            if (rect.floatH() > 0 and x >= rect.x.snap() and x < rect.right().snap() and y == rect.y.snap()) return .{ .body = header.id };
        }
        for (self.sections.items) |section| {
            const index = self.paneIndex(section.id) orelse continue;
            if (section.header_rect.floatH() > 0 and
                x >= section.header_rect.x.snap() and
                x < section.header_rect.x.snap() + section.header_rect.w.snap() and
                y >= section.header_rect.y.snap() and
                y < section.header_rect.y.snap() + section.header_rect.h.snap())
            {
                if (self.headers.items[index].hitTest(section.header_rect, x, y)) |hit| {
                    return switch (hit) {
                        .toggle => .{ .toggle = section.id },
                        .action => |action| .{ .action = .{ .id = section.id, .action = action } },
                    };
                }
                return .{ .toggle = section.id };
            }
            if (section.body_rect.floatH() > 0 and
                x >= section.body_rect.x.snap() and
                x < section.body_rect.x.snap() + section.body_rect.w.snap() and
                y >= section.body_rect.y.snap() and
                y < section.body_rect.y.snap() + section.body_rect.h.snap())
            {
                return .{ .body = section.id };
            }
        }
        return null;
    }

    pub fn bodyRect(self: *const ViewPaneContainer, id: []const u8) ?ui.Rect {
        if (self.fixed_header) |header| if (std.mem.eql(u8, id, header.id)) return self.fixed_header_rect;
        for (self.sections.items) |section| {
            if (std.mem.eql(u8, section.id, id)) return section.body_rect;
        }
        return null;
    }

    fn viewAtHit(hit: ?Hit) ?[]const u8 {
        return if (hit) |value| switch (value) {
            .toggle, .body => |id| id,
            .action => |action| action.id,
        } else null;
    }

    fn idEquals(id: ?[]const u8, other: []const u8) bool {
        return if (id) |value| std.mem.eql(u8, value, other) else false;
    }

    fn focusHeader(self: *ViewPaneContainer, id: []const u8) void {
        if (!self.model.isVisible(id)) return;
        self.active_id = id;
        self.focusFixedHeader(false);
        self.focused_header = id;
        if (self.paneIndex(id)) |index| {
            if (self.headers.items[index].body.element) |node| _ = node.focus();
        }
        self.focused_action = null;
        self.model.setActiveView(id);
        self.updateFocusedBody();
    }

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented) return;
        if (self.handleKey(event) catch false) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn handleKey(self: *ViewPaneContainer, event: *ui.KeyEvent) !bool {
        if (event.key == .escape) {
            if (self.header_press != null) {
                self.cancelHeaderDrag();
                return true;
            }
            if (self.fixed_header != null and !self.fixed_header_focused) {
                self.focusFixedHeader(true);
                return true;
            }
            if (!self.fixed_header_focused and self.focused_header != null and self.focused_action == null) return false;
        }
        if (self.fixed_header_focused) if (self.fixed_header) |header| {
            if (try header.handle_key(header.context, event)) return true;
            if (event.key == .down or event.key == .enter or event.key == .tab) {
                self.focusFixedHeader(false);
                return true;
            }
            return false;
        };
        const id = self.active_id orelse return false;
        const index = self.paneIndex(id) orelse return false;
        const pane = self.panes.items[index];
        for (self.sections.items, 0..) |section, section_index| {
            if (!std.mem.eql(u8, section.id, id) or section.header_rect.floatH() == 0) continue;
            if (!event.mods.alt and !event.mods.ctrl) {
                if (idEquals(self.focused_header, id)) {
                    const reverse_tab = event.key == .backtab or (event.key == .tab and event.mods.shift);
                    if (self.focused_action != null) {
                        self.handleToolbarKey(pane, section, section_index, event, reverse_tab);
                        return true;
                    }
                    if (event.key == .up or reverse_tab) {
                        self.focusHeader(self.sections.items[section_index -| 1].id);
                    } else if (event.key == .down) {
                        self.focusNextHeader(section_index);
                    } else if (event.key == .tab) {
                        const show = pane.show_actions.visible(!section.collapsed, false, true, self.always_show_header_actions);
                        if (show) self.focused_action = nextAction(pane.title_actions(pane.context), null, 1);
                        if (self.focused_action == null) self.focusAfterHeader(section, section_index);
                    } else if (self.sections.items.len > 1) {
                        switch (event.key) {
                            .left => self.model.setCollapsed(id, true),
                            .right => self.model.setCollapsed(id, false),
                            .enter => self.model.setCollapsed(id, !self.model.isCollapsed(id)),
                            .char => |ch| if (ch == ' ') self.model.setCollapsed(id, !self.model.isCollapsed(id)),
                            else => {},
                        }
                    }
                    return true;
                }
                if (event.key == .backtab or (event.key == .tab and event.mods.shift)) {
                    self.focusHeader(id);
                    return true;
                }
            }
            break;
        }
        const handled = try pane.handle_key(pane.context, event);
        if (!handled and self.fixed_header != null and (event.key == .up or event.key == .tab or event.key == .backtab)) {
            self.focusFixedHeader(true);
            return true;
        }
        return handled;
    }

    fn handleToolbarKey(self: *ViewPaneContainer, pane: Pane, section: Section, section_index: usize, event: *ui.KeyEvent, reverse_tab: bool) void {
        const current = self.focused_action.?;
        const actions = pane.title_actions(pane.context);
        if (reverse_tab) {
            self.focused_action = null;
            return;
        }
        switch (event.key) {
            .left => self.focused_action = nextAction(actions, current, -1) orelse current,
            .right => self.focused_action = nextAction(actions, current, 1) orelse current,
            .home => self.focused_action = nextAction(actions, null, 1),
            .end => self.focused_action = nextAction(actions, null, -1),
            .tab => self.focusAfterHeader(section, section_index),
            else => {
                const activate = event.key == .enter or (event.key == .char and event.key.char == ' ');
                if (activate and current < actions.len and actions[current].enabled) {
                    if (pane.run_title_action) |run| run(pane.context, actions[current].id);
                }
            },
        }
    }

    fn nextAction(actions: []const views.TitleAction, current: ?usize, direction: isize) ?usize {
        const end: isize = @intCast(actions.len);
        const initial: isize = if (current) |value| @intCast(value) else if (direction == 1) -1 else end;
        var index = initial + direction;
        while (index >= 0 and index < end) : (index += direction) {
            if (actions[@intCast(index)].enabled) return @intCast(index);
        }
        return null;
    }

    fn focusNextHeader(self: *ViewPaneContainer, section_index: usize) void {
        const next = self.sections.items[@min(section_index + 1, self.sections.items.len - 1)];
        if (next.header_rect.floatH() > 0) self.focusHeader(next.id);
    }

    fn focusAfterHeader(self: *ViewPaneContainer, section: Section, section_index: usize) void {
        self.focused_action = null;
        if (section.collapsed) {
            self.focusNextHeader(section_index);
        } else {
            self.focused_header = null;
            self.updateFocusedBody();
        }
    }

    pub fn cancelHeaderDrag(self: *ViewPaneContainer) void {
        if (self.header_events) |events| events.dispose();
        self.header_events = null;
        self.header_press = null;
        self.dragging_header = false;
        self.drop_target = null;
        self.drop_activity = null;
    }

    fn dropTargetAt(self: *const ViewPaneContainer, source: HeaderPress, hit: ?Hit, coordinate: usize) ?DropTarget {
        const id = viewAtHit(hit) orelse return null;
        if (std.mem.eql(u8, id, source.id) or !self.model.canMoveView(source.id)) return null;
        const vertical = self.orientation == .vertical;
        const source_coordinate = if (vertical) source.y else source.x;
        for (self.sections.items) |section| {
            if (!std.mem.eql(u8, section.id, id)) continue;
            const start = if (vertical) section.header_rect.y.snap() else section.header_rect.x.snap();
            const extent = if (vertical) ui.cell.snap(section.header_rect.floatH() + section.body_rect.floatH()) else section.header_rect.w.snap();
            // A collapsed header occupies a single row/column. Allow inserting
            // across it from either direction.
            const before = if (extent <= 1) source_coordinate > start else coordinate -| start < (extent + 1) / 2;
            return .{ .id = id, .position = if (before) .before else .after };
        }
        return null;
    }

    /// Cross-container header drops use the view descriptor service. The host
    /// supplies the composite under the pointer, including activity-bar items.
    pub fn handleHeaderDrop(self: *ViewPaneContainer, event: *const ui.MouseEvent, destination: ?DropDestination, service: *@import("../../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService) bool {
        if (!self.dragging_header) return false;
        const press = self.header_press orelse return false;
        if (event.kind == .move) {
            self.drop_activity = null;
            if (destination) |target| {
                if (self.model.canMoveTo(press.id, target.container.model)) self.drop_activity = target.rect;
            }
        } else if (event.kind == .up) {
            const target = destination orelse return false;
            if (service.moveViewsToContainer(&.{press.id}, target.container.model)) {
                self.cancelHeaderDrag();
                return true;
            }
        }
        return false;
    }

    pub fn handleHeaderMouse(self: *ViewPaneContainer, event: *const ui.MouseEvent, content: ui.Rect) ?HeaderEvent {
        return self.handleHeaderTarget(event, self.hitTest(content, event.x, event.y));
    }

    fn hitForTarget(self: *ViewPaneContainer, target: ?*ui.Node) ?Hit {
        const node = target orelse return null;
        if (self.bodyForTarget(node)) |id| return .{ .body = id };
        for (self.headers.items, self.panes.items) |*header, pane| {
            const root = header.body.element orelse continue;
            if (!root.contains(node)) continue;
            for (header.nodes.items) |item| {
                if (!item.toggle and item.node.contains(node)) return .{ .action = .{ .id = pane.id, .action = item.id } };
            }
            return .{ .toggle = pane.id };
        }
        return null;
    }

    fn onHeaderMouse(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(ctx.?));
        const hit = self.hitForTarget(event.target) orelse return;
        if (hit == .body) return;
        if (event.kind == .move) {
            self.enterPane(null);
            self.hovered_pane = viewAtHit(hit);
            if (event.current_target.?.ownerDocument().defaultView()) |window| window.pointer = .pointer;
        }
        const result = self.handleHeaderTarget(event, hit) orelse return;
        event.preventDefault();
        event.stopPropagation();
        if (self.header_press != null and self.header_events == null) {
            self.header_events = MouseEventFactory.init(self.element.?, self, onHeaderDrag) catch {
                self.cancelHeaderDrag();
                return;
            };
        }
        if (self.header_host) |host| host.action(host.context, self, result, event);
    }

    fn onHeaderDrag(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ViewPaneContainer = @ptrCast(@alignCast(ctx.?));
        const root = self.element orelse return;
        const window = root.ownerDocument().defaultView() orelse return;
        event.preventDefault();
        event.stopPropagation();
        if (event.kind == .cancel) return self.cancelHeaderDrag();
        if (event.kind == .up) if (self.header_host) |host| {
            if (host.drop(host.context, self, event)) return;
        };
        const hit = self.hitForTarget(window.elementFromPoint(event.x, event.y) catch null);
        _ = self.handleHeaderTarget(event, hit);
        if (self.dragging_header) window.pointer = .grabbing;
        if (event.kind == .move) if (self.header_host) |host| {
            _ = host.drop(host.context, self, event);
        };
    }

    fn handleHeaderTarget(self: *ViewPaneContainer, event: *const ui.MouseEvent, hit: ?Hit) ?HeaderEvent {
        const header_id: ?[]const u8 = if (hit) |value| switch (value) {
            .toggle => |id| id,
            .action => |action| action.id,
            .body => null,
        } else null;
        if (event.kind == .move) {
            const press = self.header_press orelse return null;
            if (event.y != press.y or event.x +| 1 < press.x or event.x > press.x +| 1) self.dragging_header = true;
            if (self.dragging_header) self.drop_target = self.dropTargetAt(press, hit, self.sashCoordinate(event));
            return .handled;
        }
        if (event.kind == .up) {
            const press = self.header_press orelse return null;
            defer self.cancelHeaderDrag();
            if (self.dragging_header) {
                if (self.dropTargetAt(press, hit, self.sashCoordinate(event))) |target| self.model.move(press.id, target.id, target.position);
            } else if (idEquals(header_id, press.id) and self.sections.items.len > 1) {
                self.model.setCollapsed(press.id, !self.model.isCollapsed(press.id));
            }
            return .handled;
        }
        if (event.kind != .down and event.kind != .click) return null;
        self.cancelHeaderDrag();
        const id = header_id orelse return null;
        if (event.button == .right) return .{ .context_menu = id };
        if (event.button != .left) return null;
        self.focusHeader(id);
        if (hit.? == .action) {
            const index = self.paneIndex(id) orelse return .handled;
            const action_id = hit.?.action.action;
            for (self.headers.items[index].actions, 0..) |action, action_index| {
                if (!action.enabled or !std.mem.eql(u8, action.id, action_id)) continue;
                self.focused_action = action_index;
                return .{ .action = action_id };
            }
            return .handled;
        }
        if (event.kind == .down) {
            self.header_press = .{ .id = id, .x = event.x, .y = event.y };
        } else if (self.sections.items.len > 1) {
            self.model.setCollapsed(id, !self.model.isCollapsed(id));
        }
        return .handled;
    }

    pub fn handleMouse(self: *ViewPaneContainer, event: *const ui.MouseEvent, content: ui.Rect) !bool {
        if (self.handleHeaderMouse(event, content) != null) return true;
        const hit = self.hitTest(content, event.x, event.y) orelse return false;
        if (hit != .body) return true;
        return self.handleBodyMouse(hit.body, event);
    }

    fn handleBodyMouse(self: *ViewPaneContainer, id: []const u8, event: *const ui.MouseEvent) !bool {
        if (self.fixed_header) |header| if (std.mem.eql(u8, id, header.id)) {
            if ((event.kind == .down or event.kind == .click) and event.button == .left) self.focusFixedHeader(true);
            return header.handle_mouse(header.context, event, self.fixed_header_rect);
        };
        const index = self.paneIndex(id) orelse return false;
        if ((event.kind == .down or event.kind == .click) and event.button == .left) self.setActive(id);
        const pane = self.panes.items[index];
        const rect = self.bodyRect(id) orelse return false;
        return pane.handle_mouse(pane.context, event, rect);
    }

    /// Moves the pointer into the container: only the header that contains the
    /// cell receives it, every other header is cleared. The surface resolves
    /// the hovered element and paints its `HoverStyle`.
    pub fn setHoveredAt(self: *ViewPaneContainer, x: usize, y: usize) void {
        self.hovered_pane = viewAtHit(self.hitTest(.{}, x, y));
        for (self.sections.items) |section| {
            const index = self.paneIndex(section.id) orelse continue;
            const header = &self.headers.items[index];
            if (section.header_rect.floatH() == 0) {
                header.clearHover();
                continue;
            }
            const header_x = section.header_rect.x.snap();
            const header_y = section.header_rect.y.snap();
            const header_w = section.header_rect.w.snap();
            if (x >= header_x and x < header_x + header_w and y >= header_y and y < header_y + section.header_rect.h.snap()) {
                header.setHoveredAt(x, y);
            } else {
                header.clearHover();
            }
        }
    }

    fn enterPane(self: *ViewPaneContainer, id: ?[]const u8) void {
        if (self.hovered_pane) |previous| if (!idEquals(id, previous)) {
            if (self.paneIndex(previous)) |index| {
                const pane = self.panes.items[index];
                if (pane.clear_hover) |clear| clear(pane.context);
            }
        };
        self.hovered_pane = id;
    }

    pub fn clearHover(self: *ViewPaneContainer) void {
        self.enterPane(null);
        for (self.headers.items) |*header| header.clearHover();
    }

    /// Title actions for the side-bar title toolbar when a single view is
    /// merged with the container.
    pub fn appendSecondaryActions(self: *const ViewPaneContainer, id: []const u8, menu: *Menu, service: *MenuService, context: IContext) !void {
        const index = self.paneIndex(id) orelse return;
        const pane = self.panes.items[index];
        if (pane.append_secondary_actions) |append| try append(pane.context, menu, service, context);
    }

    pub fn mergedTitleActions(self: *const ViewPaneContainer) !?[]const views.TitleAction {
        const visible = try self.model.visibleViews(self.allocator);
        defer self.allocator.free(visible);
        if (visible.len != 1 or !self.merge_view_with_container_when_single_view) return null;
        const index = self.paneIndex(visible[0].id) orelse return null;
        const pane = self.panes.items[index];
        const actions = pane.title_actions(pane.context);
        // A container menu includes the merged pane secondary actions. Its
        // own overflow button replaces the pane overflow, not primary actions.
        if (self.container_menu_action != null and actions.len > 0) {
            if (pane.overflow_action_id) |id| {
                if (std.mem.eql(u8, actions[actions.len - 1].id, id)) return actions[0 .. actions.len - 1];
            }
        }
        return actions;
    }
};
