// Port of the view lookup, opening, closing and visibility behavior in
// `src/vs/workbench/services/views/browser/viewsService.ts`.
// The terminal has merged single-view bodies, shared pane containers
// and a fixed Extensions search header. Resolve the mounted instance
// through its owning part, including after moves and workspace changes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const keys = @import("../../../common/contextkeys.zig");
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const api = @import("../common/viewsService.zig");
const descriptors_mod = @import("viewDescriptorService.zig");
const PanelPart = @import("../../../browser/parts/panel/panelPart.zig").PanelPart;
const SidebarPart = @import("../../../browser/parts/sidebar/sidebarPart.zig").SidebarPart;
const pane_mod = @import("../../../browser/parts/views/viewPaneContainer.zig");
const ViewPaneContainer = pane_mod.ViewPaneContainer;
const ActivityBarPart = @import("../../../browser/parts/activitybar/activitybarPart.zig").ActivityBarPart;
const layout_mod = @import("../../layout/browser/layoutService.zig");
const IPaneCompositePartService = @import("../../panecomposite/browser/panecomposite.zig").IPaneCompositePartService;
const Location = descriptors_mod.ViewContainerLocation;

const ViewTarget = struct {
    container: []const u8,
    location: Location,
    /// Shared panes keep layout aliases. A merged body or fixed header
    /// receives focus through the composite itself.
    pane_id: ?[]const u8 = null,
};

pub const ViewsService = struct {
    allocator: Allocator,
    on_did_change_view_visibility: api.ViewVisibilityEmitter,
    context_key_service: contextkey.IContextKeyService = undefined,
    visible_view_context_keys: std.StringHashMapUnmanaged(contextkey.IContextKey) = .empty,
    sidebar_visibility: ?Subscription = null,
    panel_visibility: ?Subscription = null,
    focused_view_context_key: ?contextkey.IContextKey = null,
    on_did_change_focused_view: @import("../../../../base/common/event.zig").Emitter(void),
    panel_focus: ?Subscription = null,
    sidebar_focus: ?Subscription = null,
    view_descriptor_service: *descriptors_mod.ViewDescriptorService,
    sidebar: *SidebarPart,
    panel: ?*PanelPart = null,
    pane_composite_service: IPaneCompositePartService = undefined,
    layout_service: layout_mod.IWorkbenchLayoutService = undefined,
    activity_bar: ?*ActivityBarPart = null,
    custom_containers: std.StringHashMapUnmanaged(*ViewPaneContainer) = .empty,

    pub fn init(allocator: Allocator, descriptors: *descriptors_mod.ViewDescriptorService, sidebar: *SidebarPart) ViewsService {
        return .{ .allocator = allocator, .on_did_change_view_visibility = .init(allocator), .on_did_change_focused_view = .init(allocator), .view_descriptor_service = descriptors, .sidebar = sidebar };
    }

    pub fn deinit(self: *ViewsService) void {
        while (self.custom_containers.count() != 0) {
            var iterator = self.custom_containers.keyIterator();
            self.disposeCustomContainer(iterator.next().?.*);
        }
        if (self.sidebar_focus) |listener| listener.dispose();
        if (self.panel_focus) |listener| listener.dispose();
        if (self.focused_view_context_key) |key| {
            key.reset();
            key.dispose();
        }
        self.on_did_change_focused_view.deinit();
        if (self.sidebar_visibility) |listener| listener.dispose();
        if (self.panel_visibility) |listener| listener.dispose();
        var bindings = self.visible_view_context_keys.iterator();
        while (bindings.next()) |entry| {
            entry.value_ptr.dispose();
            self.allocator.free(entry.key_ptr.*);
        }
        self.visible_view_context_keys.deinit(self.allocator);
        self.on_did_change_view_visibility.deinit();
        self.custom_containers.deinit(self.allocator);
    }

    pub fn attach(self: *ViewsService, panes: IPaneCompositePartService, layout: layout_mod.IWorkbenchLayoutService, service: contextkey.IContextKeyService) !void {
        self.pane_composite_service = panes;
        self.layout_service = layout;
        self.context_key_service = service;
        self.sidebar_visibility = try self.sidebar.pane.on_did_change_view_visibility.listenDisposable(self, onViewsVisibilityChanged);
        self.sidebar_focus = try self.sidebar.pane.on_did_change_view_focus.listenDisposable(self, onViewFocusChanged);
        self.focused_view_context_key = try service.createKey(keys.FocusedViewContext, .{ .string = "" });
        if (self.panel) |panel| {
            self.panel_visibility = try panel.pane.on_did_change_view_visibility.listenDisposable(self, onViewsVisibilityChanged);
            self.panel_focus = try panel.pane.on_did_change_view_focus.listenDisposable(self, onViewFocusChanged);
        }
    }

    fn onViewFocusChanged(change: api.ViewFocusChange, self: *ViewsService) !void {
        const key = self.focused_view_context_key orelse return;
        const current = key.get();
        const matches = current == .string and std.mem.eql(u8, current.string, change.id);
        // Late blur from a previous pane must not clear its successor.
        if (matches == change.focused) return;
        if (change.focused) key.set(.{ .string = change.id }) else key.reset();
        try self.on_did_change_focused_view.fire({});
    }

    fn onViewsVisibilityChanged(change: api.ViewVisibilityChange, self: *ViewsService) !void {
        const key = try self.getOrCreateActiveViewContextKey(change.id);
        key.set(.{ .boolean = change.visible });
        try self.on_did_change_view_visibility.fire(change);
    }

    fn getOrCreateActiveViewContextKey(self: *ViewsService, id: []const u8) !contextkey.IContextKey {
        if (self.visible_view_context_keys.get(id)) |key| return key;
        const name = try keys.getVisbileViewContextKey(self.allocator, id);
        defer self.allocator.free(name);
        const owned = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned);
        try self.visible_view_context_keys.ensureUnusedCapacity(self.allocator, 1);
        const key = try self.context_key_service.createKey(name, .{ .boolean = false });
        self.visible_view_context_keys.putAssumeCapacityNoClobber(owned, key);
        return key;
    }

    /// Mount a contribution into its registered view container using the
    /// same native PaneView factory and visibility events as built-ins.
    pub fn mountContributedPane(self: *ViewsService, container_id: []const u8, pane: pane_mod.Pane) !void {
        const container = self.getViewPaneContainer(container_id) orelse try self.createCustomContainer(container_id);
        errdefer if (container.panes.items.len == 0) self.disposeCustomContainer(container_id);
        try container.addPane(pane);
    }

    pub fn unmountContributedPane(self: *ViewsService, container_id: []const u8, id: []const u8) void {
        const container = self.getViewPaneContainer(container_id) orelse return;
        container.removePane(id);
        if (container.panes.items.len == 0) self.disposeCustomContainer(container_id);
    }

    pub fn getViewPaneContainer(self: *ViewsService, id: []const u8) ?*ViewPaneContainer {
        const location = self.view_descriptor_service.getViewContainerLocationById(id) orelse return null;
        return switch (location) {
            .sidebar => self.sidebar.getViewPaneContainer(id),
            .panel => if (self.panel) |panel| panel.getViewPaneContainer(id) else null,
            .auxiliary_bar => null,
        };
    }

    fn createCustomContainer(self: *ViewsService, id: []const u8) !*ViewPaneContainer {
        const descriptor = self.view_descriptor_service.getViewContainerById(id) orelse return error.UnregisteredContainer;
        if (descriptor.location == .panel) return self.createPanelContainer(id, descriptor);
        if (descriptor.location != .sidebar) return error.UnsupportedViewContainerLocation;
        if (self.sidebar.pane.getPaneComposite(id) != null) return error.UnsupportedStandaloneContainer;
        const model = try self.view_descriptor_service.getOrRegisterViewContainerModel(descriptor);
        try self.sidebar.pane.addPaneComposite(.{ .id = descriptor.id, .name = descriptor.title, .icon = descriptor.icon, .order = descriptor.order });
        errdefer self.sidebar.pane.removePaneComposite(id) catch {};
        if (self.activity_bar) |bar| try bar.addActivity(.{ .id = descriptor.id, .name = descriptor.title, .icon = descriptor.icon, .order = descriptor.order });
        errdefer if (self.activity_bar) |bar| bar.removeActivity(id) catch {};
        const container = try ViewPaneContainer.init(self.allocator, self.sidebar.io, model, &.{});
        errdefer {
            container.deinit();
            self.allocator.destroy(container);
        }
        try self.sidebar.registerViewPaneContainer(container);
        errdefer self.sidebar.unregisterViewPaneContainer(container);
        try self.custom_containers.putNoClobber(self.allocator, id, container);
        errdefer _ = self.custom_containers.remove(id);
        try self.sidebar.updateCompositeBar();
        return container;
    }

    fn createPanelContainer(self: *ViewsService, id: []const u8, descriptor: *const @import("../../../common/views.zig").ViewContainer) !*ViewPaneContainer {
        const panel = self.panel orelse return error.UnsupportedViewContainerLocation;
        if (panel.pane.getPaneComposite(id) != null) return error.UnsupportedStandaloneContainer;
        const model = try self.view_descriptor_service.getOrRegisterViewContainerModel(descriptor);
        try panel.pane.addPaneComposite(.{ .id = descriptor.id, .name = descriptor.title, .icon = descriptor.icon, .order = descriptor.order });
        errdefer panel.pane.removePaneComposite(id) catch {};
        const container = try ViewPaneContainer.init(self.allocator, self.sidebar.io, model, &.{});
        errdefer {
            container.deinit();
            self.allocator.destroy(container);
        }
        container.location = .panel;
        try panel.registerViewPaneContainer(container, descriptor.hide_if_empty);
        errdefer panel.unregisterViewPaneContainer(container);
        try self.custom_containers.putNoClobber(self.allocator, id, container);
        return container;
    }

    fn disposeCustomContainer(self: *ViewsService, id: []const u8) void {
        const registration = self.custom_containers.fetchRemove(id) orelse return;
        const container = registration.value;
        if (self.panel) |panel| if (panel.getViewPaneContainer(id) != null) {
            panel.unregisterViewPaneContainer(container);
            container.deinit();
            self.allocator.destroy(container);
            panel.pane.removePaneComposite(id) catch {};
            if (panel.pane.last_active_id) |last| if (std.mem.eql(u8, last, id)) {
                panel.pane.last_active_id = panel.pane.active_id;
            };
            if (panel.hovered_id) |hovered| if (std.mem.eql(u8, hovered, id)) {
                panel.hovered_id = null;
            };
            if (panel.visible) if (panel.pane.active_id) |next| {
                _ = panel.openPaneCompositeWithFocus(next, false) catch false;
            };
            return;
        };
        const was_active = self.sidebar.pane.active_id != null and std.mem.eql(u8, self.sidebar.pane.active_id.?, id);
        self.sidebar.unregisterViewPaneContainer(container);
        container.deinit();
        self.allocator.destroy(container);
        self.sidebar.pane.removePaneComposite(id) catch {};
        if (self.activity_bar) |bar| {
            bar.removeActivity(id) catch {};
            if (self.sidebar.pane.active_id) |next| _ = bar.setActive(next) catch false;
        }
        if (self.sidebar.pane.last_active_id) |last| {
            if (std.mem.eql(u8, last, id)) self.sidebar.pane.last_active_id = self.sidebar.pane.active_id;
        }
        if (was_active and self.sidebar.visible) {
            // PaneCompositePart.onDidDeregister opens the replacement without
            // requesting focus. Removal can also run during window disposal.
            if (self.sidebar.pane.active_id) |next| _ = self.sidebar.openPaneCompositeWithFocus(next, false) catch false;
        }
        self.sidebar.updateCompositeBar() catch {};
    }

    pub fn interface(self: *ViewsService) api.IViewsService {
        return .{ .context = self, .on_did_change_view_visibility = &self.on_did_change_view_visibility, .on_did_change_focused_view = &self.on_did_change_focused_view, .get_active_view = getActiveViewWithId, .get_view = getViewWithId, .open_view = openView, .is_view_visible = isViewVisible, .close_view = closeView };
    }

    fn resolveView(self: *ViewsService, id: []const u8) ?ViewTarget {
        const descriptors = self.view_descriptor_service;
        const model = descriptors.getViewContainerByViewId(id) orelse {
            const container = descriptors.getViewContainerById(id) orelse return null;
            if (!container.fixed_header_as_view) return null;
            return .{ .container = container.id, .location = descriptors.getViewContainerLocationById(id) orelse return null };
        };
        const descriptor = model.activeViewDescriptor(id) orelse return null;
        if (!std.mem.eql(u8, descriptor.view_id orelse descriptor.id, id)) return null;
        const container = model.container.id;
        const location = descriptors.getViewContainerLocationById(container) orelse return null;
        const part = switch (location) {
            .panel => &(self.panel orelse return null).pane,
            .sidebar => &self.sidebar.pane,
            .auxiliary_bar => return null,
        };
        // openView resolves the active descriptor before opening its
        // composite. A lazy container has no body until that first open.
        const body = part.bodies.get(container) orelse {
            const composite = part.getPaneComposite(container) orelse return null;
            if (composite.factory == null) return null;
            return .{ .container = container, .location = location, .pane_id = descriptor.id };
        };
        if (body.single_view) |view| {
            if (!std.mem.eql(u8, view.id, id)) return null;
            return .{ .container = container, .location = location };
        }
        return .{ .container = container, .location = location, .pane_id = descriptor.id };
    }

    fn getView(self: *ViewsService, target: ViewTarget, id: []const u8) ?*anyopaque {
        if (self.getViewPaneContainer(target.container)) |container| return container.getView(id);
        const part = switch (target.location) {
            .panel => &(self.panel orelse return null).pane,
            .sidebar => &self.sidebar.pane,
            .auxiliary_bar => return null,
        };
        const body = part.bodies.get(target.container) orelse return null;
        const view = body.single_view orelse return null;
        if (!std.mem.eql(u8, view.id, id)) return null;
        return view.get(view.context);
    }

    fn getActiveViewPaneContainer(self: *ViewsService, id: []const u8, location: Location) ?*ViewPaneContainer {
        if (!self.isViewContainerVisible(id, location)) return null;
        return self.getViewPaneContainer(id);
    }

    fn partForLocation(location: Location) layout_mod.Parts {
        return switch (location) {
            .sidebar => .sidebar,
            .panel => .panel,
            .auxiliary_bar => .auxiliarybar,
        };
    }

    fn isViewContainerVisible(self: *ViewsService, id: []const u8, location: Location) bool {
        if (!self.layout_service.isVisible(partForLocation(location))) return false;
        const active = self.pane_composite_service.getActivePaneComposite(location) orelse return false;
        return std.mem.eql(u8, id, active.id);
    }

    fn getViewWithId(context: *anyopaque, id: []const u8) ?*anyopaque {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        return self.getView(self.resolveView(id) orelse return null, id);
    }

    fn getActiveView(self: *ViewsService, target: ViewTarget, id: []const u8) ?*anyopaque {
        if (!self.isViewContainerVisible(target.container, target.location)) return null;
        if (target.pane_id) |pane_id| {
            const container = self.getViewPaneContainer(target.container) orelse return null;
            if (!container.model.isVisible(pane_id)) return null;
            return container.getView(id);
        }
        return self.getView(target, id);
    }

    fn getActiveViewWithId(context: *anyopaque, id: []const u8) ?*anyopaque {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        return self.getActiveView(self.resolveView(id) orelse return null, id);
    }

    fn isViewVisible(context: *anyopaque, id: []const u8) bool {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        const target = self.resolveView(id) orelse return false;
        _ = self.getActiveView(target, id) orelse return false;
        const pane_id = target.pane_id orelse return true;
        const container = self.getViewPaneContainer(target.container) orelse return false;
        return container.isBodyVisible(pane_id);
    }

    fn openView(context: *anyopaque, id: []const u8, focus: bool) !?*anyopaque {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        const target = self.resolveView(id) orelse return null;
        if (!try self.pane_composite_service.openPaneComposite(target.container, target.location, target.pane_id == null and focus)) return null;
        if (target.pane_id) |pane_id| {
            const container = self.getActiveViewPaneContainer(target.container, target.location) orelse return null;
            container.model.setVisible(pane_id, true);
            container.model.setCollapsed(pane_id, false);
            container.setActive(pane_id);
            if (focus) self.layout_service.focusPart(partForLocation(target.location));
        }
        return self.getView(target, id);
    }

    fn closeView(context: *anyopaque, id: []const u8) !void {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        const target = self.resolveView(id) orelse return;
        _ = self.getActiveView(target, id) orelse return;
        if (target.pane_id) |pane_id| {
            const container = self.getViewPaneContainer(target.container) orelse return;
            const visible = try container.model.visibleViews(self.allocator);
            defer self.allocator.free(visible);
            if (visible.len > 1) {
                container.model.setCollapsed(pane_id, true);
                return;
            }
        }
        try self.layout_service.setPartHidden(true, partForLocation(target.location));
    }
};
