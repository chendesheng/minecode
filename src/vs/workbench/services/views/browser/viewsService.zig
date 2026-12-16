// Port of the view lookup, opening, closing and visibility behavior in
// `src/vs/workbench/services/views/browser/viewsService.ts`.
// Terminal composites have explicit native view factories. Registrations
// borrow their mounted view slots instead of creating DOM views through
// constructor reflection. Descriptor IDs retain their existing terminal aliases.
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
const Model = @import("../common/viewContainerModel.zig").ViewContainerModel;
const ActivityBarPart = @import("../../../browser/parts/activitybar/activitybarPart.zig").ActivityBarPart;
const layout_mod = @import("../../layout/browser/layoutService.zig");
const IPaneCompositePartService = @import("../../panecomposite/browser/panecomposite.zig").IPaneCompositePartService;
const Location = descriptors_mod.ViewContainerLocation;

/// A standalone single-view composite uses its container ID. A view in a
/// ViewPaneContainer resolves its current descriptor model, including moves.
pub const ViewLocation = union(enum) { descriptor: []const u8, container: []const u8 };

pub const ViewRegistration = struct {
    id: []const u8,
    location: ViewLocation,
    context: *anyopaque,
    get: *const fn (*anyopaque) ?*anyopaque,

    pub fn pointerSlot(comptime View: type, slot: *?*View, location: ViewLocation) ViewRegistration {
        return .{ .id = View.ID, .location = location, .context = @ptrCast(slot), .get = struct {
            fn get(context: *anyopaque) ?*anyopaque {
                const value: *?*View = @ptrCast(@alignCast(context));
                return if (value.*) |view| view else null;
            }
        }.get };
    }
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
    view_registrations: std.StringHashMapUnmanaged(ViewRegistration) = .empty,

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
        self.view_registrations.deinit(self.allocator);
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

    pub fn registerView(self: *ViewsService, registration: ViewRegistration) !void {
        try self.view_registrations.putNoClobber(self.allocator, registration.id, registration);
    }

    pub fn deregisterView(self: *ViewsService, id: []const u8) void {
        _ = self.view_registrations.remove(id);
    }

    /// Mount a contribution into its registered view container using the
    /// same native PaneView factory and visibility events as built-ins.
    pub fn mountContributedPane(self: *ViewsService, container_id: []const u8, pane: pane_mod.Pane) !void {
        const container = self.getViewPaneContainer(container_id) orelse try self.createCustomContainer(container_id);
        errdefer if (container.panes.items.len == 0) self.disposeCustomContainer(container_id);
        try self.registerView(.{
            .id = pane.id,
            .location = .{ .descriptor = pane.id },
            .context = pane.context,
            .get = identityView,
        });
        errdefer self.deregisterView(pane.id);
        try container.addPane(pane);
    }

    pub fn unmountContributedPane(self: *ViewsService, container_id: []const u8, id: []const u8) void {
        self.deregisterView(id);
        const container = self.getViewPaneContainer(container_id) orelse return;
        container.removePane(id);
        if (container.panes.items.len == 0) self.disposeCustomContainer(container_id);
    }

    fn identityView(context: *anyopaque) ?*anyopaque {
        return context;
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
        const model = try self.allocator.create(Model);
        errdefer self.allocator.destroy(model);
        model.* = .init(self.allocator, .{ .id = descriptor.id, .title = descriptor.title, .icon = "" });
        errdefer model.deinit();
        try self.sidebar.pane.addPaneComposite(.{ .id = descriptor.id, .name = descriptor.title, .icon = descriptor.icon, .order = descriptor.order });
        errdefer self.sidebar.pane.removePaneComposite(id) catch {};
        if (self.activity_bar) |bar| try bar.addActivity(.{ .id = descriptor.id, .name = descriptor.title, .icon = descriptor.icon, .order = descriptor.order });
        errdefer if (self.activity_bar) |bar| bar.removeActivity(id) catch {};
        const container = try self.sidebar.createViewPaneContainer(self.view_descriptor_service, model, &.{});
        errdefer self.sidebar.disposeViewPaneContainer(self.view_descriptor_service, container);
        try self.custom_containers.putNoClobber(self.allocator, id, container);
        errdefer _ = self.custom_containers.remove(id);
        try self.sidebar.updateCompositeBar();
        return container;
    }

    fn createPanelContainer(self: *ViewsService, id: []const u8, descriptor: *const @import("../../../common/views.zig").ViewContainer) !*ViewPaneContainer {
        const panel = self.panel orelse return error.UnsupportedViewContainerLocation;
        if (panel.pane.getPaneComposite(id) != null) return error.UnsupportedStandaloneContainer;
        const model = try self.allocator.create(Model);
        errdefer self.allocator.destroy(model);
        model.* = .init(self.allocator, .{ .id = descriptor.id, .title = descriptor.title, .icon = "" });
        errdefer model.deinit();
        try panel.pane.addPaneComposite(.{ .id = descriptor.id, .name = descriptor.title, .icon = descriptor.icon, .order = descriptor.order });
        errdefer panel.pane.removePaneComposite(id) catch {};
        try self.view_descriptor_service.registerViewContainerModel(model);
        errdefer self.view_descriptor_service.unregisterViewContainerModel(model);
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
        const model = container.model;
        if (self.panel) |panel| if (panel.getViewPaneContainer(id) != null) {
            panel.unregisterViewPaneContainer(container);
            self.view_descriptor_service.unregisterViewContainerModel(model);
            container.deinit();
            self.allocator.destroy(container);
            model.deinit();
            self.allocator.destroy(model);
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
        self.sidebar.disposeViewPaneContainer(self.view_descriptor_service, container);
        model.deinit();
        self.allocator.destroy(model);
        self.sidebar.pane.removePaneComposite(id) catch {};
        if (self.activity_bar) |bar| {
            bar.removeActivity(id) catch {};
            if (self.sidebar.pane.active_id) |next| _ = bar.setActive(next) catch false;
        }
        if (self.sidebar.pane.last_active_id) |last| {
            if (std.mem.eql(u8, last, id)) self.sidebar.pane.last_active_id = self.sidebar.pane.active_id;
        }
        if (was_active and self.sidebar.visible) {
            if (self.sidebar.pane.active_id) |next| _ = self.sidebar.openPaneComposite(next) catch false;
        }
        self.sidebar.updateCompositeBar() catch {};
    }

    pub fn interface(self: *ViewsService) api.IViewsService {
        return .{ .context = self, .on_did_change_view_visibility = &self.on_did_change_view_visibility, .on_did_change_focused_view = &self.on_did_change_focused_view, .get_active_view = getActiveViewWithId, .get_view = getViewWithId, .open_view = openView, .is_view_visible = isViewVisible, .close_view = closeView };
    }

    fn resolveView(self: *ViewsService, id: []const u8) ?ViewRegistration {
        if (self.view_registrations.get(id)) |registered| return registered;
        // Like openView, require an active descriptor before resolving a
        // composite. Its registered body can be mounted by openPaneComposite.
        const model = self.view_descriptor_service.getViewContainerByViewId(id) orelse return null;
        const container = model.container.id;
        const location = self.view_descriptor_service.getViewContainerLocationById(container) orelse return null;
        const part = switch (location) {
            .panel => &(self.panel orelse return null).pane,
            .sidebar => &self.sidebar.pane,
            .auxiliary_bar => return null,
        };
        const body = part.bodies.get(container) orelse return null;
        const view = body.single_view orelse return null;
        if (!std.mem.eql(u8, view.id, id)) return null;
        return .{ .id = id, .location = .{ .container = container }, .context = view.context, .get = view.get };
    }

    fn containerId(self: *ViewsService, registration: ViewRegistration) ?[]const u8 {
        return switch (registration.location) {
            .container => |id| id,
            .descriptor => |id| if (self.view_descriptor_service.getViewContainerByViewId(id)) |model| model.container.id else null,
        };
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
        const registration = self.resolveView(id) orelse return null;
        _ = self.containerId(registration) orelse return null;
        return registration.get(registration.context);
    }

    fn getActiveViewWithId(context: *anyopaque, id: []const u8) ?*anyopaque {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        const registration = self.resolveView(id) orelse return null;
        const container = self.containerId(registration) orelse return null;
        const location = self.view_descriptor_service.getViewContainerLocationById(container) orelse return null;
        if (!self.isViewContainerVisible(container, location)) return null;
        if (registration.location == .descriptor) {
            const pane_container = self.getActiveViewPaneContainer(container, location) orelse return null;
            if (!pane_container.model.isVisible(registration.location.descriptor)) return null;
        }
        return registration.get(registration.context);
    }

    fn isViewVisible(context: *anyopaque, id: []const u8) bool {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        _ = getActiveViewWithId(context, id) orelse return false;
        const registration = self.resolveView(id) orelse return false;
        if (registration.location == .container) return true;
        const container = self.containerId(registration) orelse return false;
        const location = self.view_descriptor_service.getViewContainerLocationById(container) orelse return false;
        const pane_container = self.getActiveViewPaneContainer(container, location) orelse return false;
        return pane_container.isBodyVisible(registration.location.descriptor);
    }

    fn openView(context: *anyopaque, id: []const u8, focus: bool) !?*anyopaque {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        const registration = self.resolveView(id) orelse return null;
        const container = self.containerId(registration) orelse return null;
        const location = self.view_descriptor_service.getViewContainerLocationById(container) orelse return null;
        if (!try self.pane_composite_service.openPaneComposite(container, location, registration.location == .container and focus)) return null;
        if (registration.location == .descriptor) {
            const pane_container = self.getActiveViewPaneContainer(container, location) orelse return null;
            const view_id = registration.location.descriptor;
            pane_container.model.setVisible(view_id, true);
            pane_container.model.setCollapsed(view_id, false);
            pane_container.setActive(view_id);
            if (focus) self.layout_service.focusPart(partForLocation(location));
        }
        return registration.get(registration.context);
    }

    fn closeView(context: *anyopaque, id: []const u8) !void {
        const self: *ViewsService = @ptrCast(@alignCast(context));
        _ = getActiveViewWithId(context, id) orelse return;
        const registration = self.resolveView(id) orelse return;
        const container = self.containerId(registration) orelse return;
        const location = self.view_descriptor_service.getViewContainerLocationById(container) orelse return;
        if (registration.location == .descriptor) {
            const pane_container = self.getActiveViewPaneContainer(container, location) orelse return;
            const visible = try pane_container.model.visibleViews(self.allocator);
            defer self.allocator.free(visible);
            if (visible.len > 1) {
                pane_container.model.setCollapsed(registration.location.descriptor, true);
                return;
            }
        }
        try self.layout_service.setPartHidden(true, partForLocation(location));
    }
};
