// Port of src/vs/workbench/browser/parts/paneCompositePartService.ts.
// The terminal mounts the sidebar and panel (no auxiliary bar). The native
// opener supplies lazy view creation and host focus; part state remains in
// the corresponding PaneCompositePart rather than the command handlers.
const std = @import("std");
const views = @import("../../common/views.zig");
const SidebarPart = @import("sidebar/sidebarPart.zig").SidebarPart;
const PanelPart = @import("panel/panelPart.zig").PanelPart;
const pane = @import("paneCompositePart.zig");
const PaneCompositeBar = @import("paneCompositeBar.zig").PaneCompositeBar;
const ViewDescriptorService = @import("../../services/views/browser/viewDescriptorService.zig").ViewDescriptorService;
const IPaneCompositePartService = @import("../../services/panecomposite/browser/panecomposite.zig").IPaneCompositePartService;

pub const PaneCompositePartService = struct {
    sidebar: *SidebarPart,
    panel: *PanelPart,
    host: struct {
        context: *anyopaque,
        open: *const fn (*anyopaque, []const u8, views.ViewContainerLocation, bool) anyerror!bool,
    },

    /// Explicit factory registration replaces the browser instantiation
    /// descriptors. Populate each part from the registry in view order.
    pub fn populateParts(sidebar: *SidebarPart, panel: *PanelPart, descriptors: *ViewDescriptorService) !void {
        try populatePart(&sidebar.pane, null, descriptors);
        try populatePart(&panel.pane, &panel.composite_bar, descriptors);
    }

    fn populatePart(part: *pane.PaneCompositePart, bar: ?*PaneCompositeBar, descriptors: *ViewDescriptorService) !void {
        const containers = try descriptors.getViewContainersByLocation(part.location, part.allocator);
        defer part.allocator.free(containers);
        views.sortByOrder(containers);
        for (containers) |container| {
            if (container.lazy_mount) continue;
            if (part.location == .sidebar and container.hide_if_empty) {
                // Hidden containers may acquire their first pane later.
                // The descriptor model survives across those mounts.
                const registry = descriptors.views_registry orelse continue;
                for (registry.entries.items) |entry| {
                    if (std.mem.eql(u8, entry.container_id, container.id)) break;
                } else continue;
                const model = try descriptors.getOrRegisterViewContainerModel(container);
                if (!model.hasActiveViewDescriptors()) continue;
            }
            try part.addPaneComposite(.{
                .id = container.id,
                .name = container.title,
                .order = container.order,
                .icon = container.icon,
                .visibility_key = container.visibility_key,
            });
            if (bar) |composite_bar| {
                const model = try descriptors.getOrRegisterViewContainerModel(container);
                if (container.hide_if_empty) try composite_bar.onDidRegisterViewContainer(part, model);
            }
        }
    }

    pub fn interface(self: *PaneCompositePartService) IPaneCompositePartService {
        return .{
            .context = self,
            .allocator = self.sidebar.allocator,
            .open_composite = openPaneComposite,
            .active_composite = getActivePaneComposite,
            .last_active_id = getLastActivePaneCompositeId,
            .restore_last_active_id = restoreLastActivePaneCompositeId,
            .visible_ids = getVisiblePaneCompositeIds,
            .hide_active = hideActivePaneComposite,
        };
    }

    fn getPartByLocation(self: *PaneCompositePartService, location: views.ViewContainerLocation) ?*pane.PaneCompositePart {
        return switch (location) {
            .sidebar => &self.sidebar.pane,
            .panel => &self.panel.pane,
            .auxiliary_bar => null,
        };
    }

    fn openPaneComposite(context: *anyopaque, id: []const u8, location: views.ViewContainerLocation, focus: bool) !bool {
        const self: *PaneCompositePartService = @ptrCast(@alignCast(context));
        const part = self.getPartByLocation(location) orelse return false;
        if (part.getPaneComposite(id) == null) return false;
        return self.host.open(self.host.context, id, location, focus);
    }

    fn getActivePaneComposite(context: *anyopaque, location: views.ViewContainerLocation) ?pane.PaneCompositeDescriptor {
        const self: *PaneCompositePartService = @ptrCast(@alignCast(context));
        const part = self.getPartByLocation(location) orelse return null;
        return part.getActivePaneComposite();
    }

    fn getLastActivePaneCompositeId(context: *anyopaque, location: views.ViewContainerLocation) ?[]const u8 {
        const self: *PaneCompositePartService = @ptrCast(@alignCast(context));
        const part = self.getPartByLocation(location) orelse return null;
        return part.last_active_id;
    }

    fn restoreLastActivePaneCompositeId(context: *anyopaque, location: views.ViewContainerLocation, id: ?[]const u8) void {
        const self: *PaneCompositePartService = @ptrCast(@alignCast(context));
        const part = self.getPartByLocation(location) orelse return;
        part.restoreLastActivePaneCompositeId(id);
    }

    fn getVisiblePaneCompositeIds(context: *anyopaque, location: views.ViewContainerLocation, allocator: std.mem.Allocator) ![][]const u8 {
        const self: *PaneCompositePartService = @ptrCast(@alignCast(context));
        return switch (location) {
            .sidebar => self.sidebar.getVisiblePaneCompositeIds(allocator),
            .panel => self.panel.pane.getVisiblePaneCompositeIds(allocator),
            .auxiliary_bar => allocator.alloc([]const u8, 0),
        };
    }

    fn hideActivePaneComposite(context: *anyopaque, location: views.ViewContainerLocation) !void {
        const self: *PaneCompositePartService = @ptrCast(@alignCast(context));
        switch (location) {
            .sidebar => try self.sidebar.hideActivePaneComposite(),
            .panel => try self.panel.hideActivePaneComposite(),
            .auxiliary_bar => {},
        }
    }
};
