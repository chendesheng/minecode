// Port of the custom tree-view and container registration in
// src/vs/workbench/api/browser/viewsExtensionPoint.ts. The terminal's
// existing ViewsRegistry/ViewDescriptorService own descriptor and model
// events. Sidebar and panel tree panes use the shared ViewPaneContainer factory;
// webview and secondary sidebar contributions remain unported.
const std = @import("std");
const features = @import("../../services/extensionManagement/common/extensionFeatures.zig");
const views = @import("../../common/views.zig");
const codicons = @import("../../../base/common/codicons.zig");
const terminal_icon = @import("../../../platform/theme/common/iconPresentation.zig");
const keys = @import("../../../platform/contextkey/common/contextkey.zig");
const ViewsService = @import("../../services/views/browser/viewsService.zig").ViewsService;
const CustomTreeView = @import("../../browser/parts/views/treeView.zig").CustomTreeView;
const extension_points = @import("../../services/extensions/common/extensionsRegistry.zig");
const Disposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const Allocator = std.mem.Allocator;
const Commands = @import("../../browser/commands.zig").CommandRegistry;
const actions = @import("../../../platform/actions/common/actions.zig");
const IViewsService = @import("../../services/views/common/viewsService.zig").IViewsService;
const Value = std.json.Value;

pub const ViewsExtensionPoint = struct {
    allocator: Allocator,
    storage: std.heap.ArenaAllocator,
    service: *ViewsService,
    context_keys: *keys.ContextKeyService,
    commands: *Commands,
    host: @import("../../browser/parts/views/treeView.zig").Host,
    containers: std.ArrayList(ContainerRegistration) = .empty,
    handlers: [2]Disposable = .{ .none, .none },
    tree_views: std.StringHashMapUnmanaged(Registration) = .empty,
    listener: ?usize = null,
    activation_enabled: bool = false,

    const Registration = struct {
        tree: *CustomTreeView,
        extension_id: []const u8,
        container: []const u8,
        requested_container: []const u8,
        when: ?*const keys.Expr,
        focus_command: ?[]const u8,
        title: []const u8,
        description: []const u8 = "",
        badge: ?i64 = null,
        owned_title: ?[]u8 = null,
        owned_description: ?[]u8 = null,
        rendered_title: ?[]u8 = null,
    };
    const ContainerRegistration = struct { id: []const u8, extension_id: []const u8 };

    const FocusAction = struct {
        service: IViewsService,
        id: []const u8,
        fn run(context: *anyopaque) !void {
            const self: *FocusAction = @ptrCast(@alignCast(context));
            _ = try self.service.open_view(self.service.context, self.id, true);
        }
    };

    pub fn init(a: Allocator, service: *ViewsService, context_keys: *keys.ContextKeyService, commands: *Commands, host: @import("../../browser/parts/views/treeView.zig").Host) ViewsExtensionPoint {
        return .{ .allocator = a, .storage = .init(a), .service = service, .context_keys = context_keys, .commands = commands, .host = host };
    }

    pub fn deinit(self: *ViewsExtensionPoint) void {
        for (self.handlers) |handler| handler.dispose();
        if (self.listener) |listener| self.context_keys.onDidChangeContext.unlisten(listener);
        var iterator = self.tree_views.valueIterator();
        while (iterator.next()) |entry| {
            const id = entry.tree.id;
            if (entry.focus_command) |command| self.commands.unregister(command);
            self.service.view_descriptor_service.views_registry.?.deregisterViews(&.{id}, entry.container) catch {};
            self.service.unmountContributedPane(entry.container, id);
            entry.tree.deinit();
            if (entry.owned_title) |old| self.allocator.free(old);
            if (entry.owned_description) |old| self.allocator.free(old);
            if (entry.rendered_title) |old| self.allocator.free(old);
        }
        self.tree_views.deinit(self.allocator);
        for (self.containers.items) |entry| self.service.view_descriptor_service.registry.deregister(entry.id) catch {};
        self.containers.deinit(self.allocator);
        self.storage.deinit();
    }

    pub fn getTreeView(self: *ViewsExtensionPoint, id: []const u8) ?*CustomTreeView {
        return if (self.tree_views.get(id)) |entry| entry.tree else null;
    }

    pub fn registerExtensionPoints(self: *ViewsExtensionPoint, registry: *extension_points.ExtensionsRegistry) !void {
        if (self.listener == null) self.listener = try self.context_keys.onDidChangeContext.listen(self, contextChanged);
        // Upstream registers all containers before resolving any view targets.
        const containers = registry.getExtensionPoint("viewsContainers") orelse try registry.registerExtensionPoint("viewsContainers");
        self.handlers[0] = try containers.setHandler(.{ .context = self, .handle = handleContainers });
        const contributed_views = registry.getExtensionPoint("views") orelse try registry.registerExtensionPoint("views");
        self.handlers[1] = try contributed_views.setHandler(.{ .context = self, .handle = handleViews });
    }

    fn handleContainers(context: *anyopaque, users: []const extension_points.ExtensionPointUser, delta: extension_points.ExtensionPointUserDelta) !void {
        const self: *ViewsExtensionPoint = @ptrCast(@alignCast(context));
        // Move surviving views to Explorer before deregistering their container.
        // Upstream's view-container registry does this before handling views.
        var index = self.containers.items.len;
        while (index > 0) {
            index -= 1;
            const registration = self.containers.items[index];
            for (delta.removed) |user| {
                if (!std.ascii.eqlIgnoreCase(registration.extension_id, user.description.identifier)) continue;
                var iterator = self.tree_views.valueIterator();
                while (iterator.next()) |entry| {
                    if (eq(entry.container, registration.id)) try self.moveView(entry, "explorer");
                }
                try self.service.view_descriptor_service.registry.deregister(registration.id);
                _ = self.containers.orderedRemove(index);
                break;
            }
        }
        for (users) |user| try self.registerContainers(user.description.identifier, user.value);
        // An extension can contribute a container after a view targeting it.
        var iterator = self.tree_views.valueIterator();
        while (iterator.next()) |entry| {
            if (!eq(entry.container, entry.requested_container) and self.service.view_descriptor_service.registry.get(entry.requested_container) != null)
                try self.moveView(entry, entry.requested_container);
        }
    }

    fn handleViews(context: *anyopaque, users: []const extension_points.ExtensionPointUser, delta: extension_points.ExtensionPointUserDelta) !void {
        const self: *ViewsExtensionPoint = @ptrCast(@alignCast(context));
        var removed: std.ArrayList([]const u8) = .empty;
        defer removed.deinit(self.allocator);
        var iterator = self.tree_views.iterator();
        while (iterator.next()) |entry| {
            for (delta.removed) |user| {
                if (std.ascii.eqlIgnoreCase(user.description.identifier, entry.value_ptr.extension_id)) {
                    try removed.append(self.allocator, entry.key_ptr.*);
                    break;
                }
            }
        }
        for (removed.items) |id| {
            const entry = self.tree_views.fetchRemove(id).?.value;
            if (entry.focus_command) |command| self.commands.unregister(command);
            try self.service.view_descriptor_service.views_registry.?.deregisterViews(&.{id}, entry.container);
            self.service.unmountContributedPane(entry.container, id);
            entry.tree.deinit();
            if (entry.owned_title) |old| self.allocator.free(old);
            if (entry.owned_description) |old| self.allocator.free(old);
            if (entry.rendered_title) |old| self.allocator.free(old);
        }
        for (users) |user| try self.registerViews(user.description.identifier, user.value);
    }

    fn moveView(self: *ViewsExtensionPoint, entry: *Registration, destination: []const u8) !void {
        const registry = self.service.view_descriptor_service.views_registry.?;
        const container = self.service.view_descriptor_service.registry.get(destination) orelse return;
        const id = entry.tree.id;
        const descriptor = registry.getView(id) orelse return;
        try registry.deregisterViews(&.{id}, entry.container);
        self.service.unmountContributedPane(entry.container, id);
        try registry.registerViews(&.{descriptor}, container.id);
        try self.service.mountContributedPane(container.id, entry.tree.pane());
        entry.container = container.id;
    }

    pub fn enableActivation(self: *ViewsExtensionPoint) void {
        self.activation_enabled = true;
        var iterator = self.tree_views.valueIterator();
        while (iterator.next()) |entry| entry.tree.enableActivation();
    }

    fn registerContainers(self: *ViewsExtensionPoint, extension_id: []const u8, contributions: Value) !void {
        try self.registerContainersInLocation(extension_id, field(contributions, "activitybar"), .sidebar);
        try self.registerContainersInLocation(extension_id, field(contributions, "panel"), .panel);
    }

    fn registerContainersInLocation(self: *ViewsExtensionPoint, extension_id: []const u8, contributions: Value, location: views.ViewContainerLocation) !void {
        if (contributions != .array) return;
        const a = self.storage.allocator();
        const registry = self.service.view_descriptor_service.registry;
        for (contributions.array.items) |item| {
            const name = string(field(item, "id")) orelse continue;
            const title = string(field(item, "title")) orelse continue;
            if (name.len == 0) continue;
            var valid = true;
            for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') {
                valid = false;
            };
            if (!valid) continue;
            const id = try std.fmt.allocPrint(a, "workbench.view.extension.{s}", .{name});
            if (registry.get(id) != null) continue;
            const owner = try a.dupe(u8, extension_id);
            try self.containers.ensureUnusedCapacity(self.allocator, 1);
            _ = try registry.register(.{
                .id = id,
                .title = try a.dupe(u8, title),
                .icon = terminal_icon.codicon(codicons.Codicon.layers, "V"),
                .hide_if_empty = true,
                .order = 20 + self.containers.items.len,
            }, location, .{});
            self.containers.appendAssumeCapacity(.{ .id = id, .extension_id = owner });
        }
    }

    fn registerViews(self: *ViewsExtensionPoint, extension_id: []const u8, contribution: Value) !void {
        if (contribution != .object) return;
        const a = self.storage.allocator();
        const registry = self.service.view_descriptor_service.views_registry.?;
        for (contribution.object.keys(), contribution.object.values()) |container_key, value| {
            if (value != .array) continue;
            // The native built-in view container IDs are their existing aliases.
            const custom_id = try std.fmt.allocPrint(a, "workbench.view.extension.{s}", .{container_key});
            const container_id: []const u8 = if (eq(container_key, "explorer") or eq(container_key, "scm") or eq(container_key, "debug") or eq(container_key, "test") or eq(container_key, "remote")) container_key else custom_id;
            const container = self.service.view_descriptor_service.registry.get(container_id) orelse self.service.view_descriptor_service.registry.get("explorer") orelse continue;
            if (container.location == .auxiliary_bar) continue;
            for (value.array.items, 0..) |item, index| {
                const kind = string(field(item, "type")) orelse "tree";
                if (!eq(kind, "tree")) continue;
                const id = string(field(item, "id")) orelse continue;
                const name = string(field(item, "name")) orelse continue;
                if (id.len == 0 or registry.getView(id) != null) continue;
                const owned_id = try a.dupe(u8, id);
                const owned_name = try a.dupe(u8, name);
                const owner = try a.dupe(u8, extension_id);
                const requested_container = try a.dupe(u8, container_id);
                const visibility = string(field(item, "visibility")) orelse "visible";
                var when: ?*const keys.Expr = null;
                if (string(field(item, "when"))) |expression| {
                    var parser = keys.Parser.init(a, .{});
                    defer parser.deinit();
                    when = try parser.parse(try a.dupe(u8, expression));
                    // Invalid expressions do not expose an unauthorized view.
                    if (when == null) continue;
                }
                const tree = try CustomTreeView.create(self.allocator, owned_id, owned_name, self.host);
                errdefer tree.deinit();
                try self.tree_views.ensureUnusedCapacity(self.allocator, 1);
                try registry.registerViews(&.{.{
                    .id = owned_id,
                    .name = owned_name,
                    .visible = !eq(visibility, "hidden"),
                    .available = self.context_keys.contextMatchesRules(when),
                    .collapsed = eq(visibility, "collapsed") or eq(container.id, "explorer") or eq(container.id, "scm"),
                    // Until custom pane moves can transfer factories, their
                    // instance remains in the container specified by the manifest.
                    .can_move = false,
                    .order = 100 + index,
                }}, container.id);
                self.service.mountContributedPane(container.id, tree.pane()) catch |err| {
                    try registry.deregisterViews(&.{owned_id}, container.id);
                    if (err == error.UnsupportedStandaloneContainer or err == error.UnsupportedViewContainerLocation) {
                        tree.deinit();
                        continue;
                    }
                    return err;
                };
                errdefer {
                    registry.deregisterViews(&.{owned_id}, container.id) catch {};
                    self.service.unmountContributedPane(container.id, owned_id);
                }
                const focus_command = try self.registerFocusCommand(owned_id, owned_name, container.title, when);
                if (self.activation_enabled) tree.enableActivation();
                self.tree_views.putAssumeCapacityNoClobber(owned_id, .{ .tree = tree, .extension_id = owner, .container = container.id, .requested_container = requested_container, .when = when, .focus_command = focus_command, .title = owned_name });
            }
        }
    }

    fn registerFocusCommand(self: *ViewsExtensionPoint, id: []const u8, name: []const u8, category: []const u8, when: ?*const keys.Expr) !?[]const u8 {
        const a = self.storage.allocator();
        const command = try std.fmt.allocPrint(a, "{s}.focus", .{id});
        if (self.commands.get(command) != null) return null;
        const action = try a.create(FocusAction);
        action.* = .{ .service = self.service.interface(), .id = id };
        try self.commands.registerCommand(.{
            .id = command,
            .context = action,
            .run = FocusAction.run,
        }, .{ .id = command, .title = try std.fmt.allocPrint(a, "Focus on {s} View", .{name}), .category = category }, .{});
        if (self.commands.registrations.getPtr(command)) |registration| {
            if (registration.palette_registration) |tracked| {
                if (tracked.menuItemPtr()) |menu| {
                    menu.when = when;
                    self.commands.menus.on_did_change.fire(.{ .menu = actions.menu_ids.CommandPalette }) catch {};
                }
            }
        }
        return command;
    }

    pub fn setTitle(self: *ViewsExtensionPoint, id: []const u8, title: []const u8, description: []const u8) !void {
        const entry = self.tree_views.getPtr(id) orelse return error.UnknownView;
        const next_title = try self.allocator.dupe(u8, title);
        errdefer self.allocator.free(next_title);
        const next_description = try self.allocator.dupe(u8, description);
        if (entry.owned_title) |old| self.allocator.free(old);
        if (entry.owned_description) |old| self.allocator.free(old);
        entry.owned_title = next_title;
        entry.owned_description = next_description;
        entry.title = next_title;
        entry.description = next_description;
        try self.updateTitle(entry);
    }

    pub fn setBadge(self: *ViewsExtensionPoint, id: []const u8, value: ?i64) !void {
        const entry = self.tree_views.getPtr(id) orelse return error.UnknownView;
        entry.badge = value;
        try self.updateTitle(entry);
    }

    fn updateTitle(self: *ViewsExtensionPoint, entry: *Registration) !void {
        const next: []u8 = if (entry.description.len > 0 and entry.badge != null)
            try std.fmt.allocPrint(self.allocator, "{s} — {s} ({d})", .{ entry.title, entry.description, entry.badge.? })
        else if (entry.description.len > 0)
            try std.fmt.allocPrint(self.allocator, "{s} — {s}", .{ entry.title, entry.description })
        else if (entry.badge) |badge|
            try std.fmt.allocPrint(self.allocator, "{s} ({d})", .{ entry.title, badge })
        else
            try self.allocator.dupe(u8, entry.title);
        if (self.service.getViewPaneContainer(entry.container)) |container| container.setPaneTitle(entry.tree.id, next);
        if (entry.rendered_title) |old| self.allocator.free(old);
        entry.rendered_title = next;
        self.host.changed(self.host.context);
    }

    fn contextChanged(_: keys.ContextKeyChangeEvent, self: *ViewsExtensionPoint) !void {
        var iterator = self.tree_views.valueIterator();
        while (iterator.next()) |entry| {
            if (entry.when) |expression| self.service.view_descriptor_service.setViewAvailable(entry.tree.id, self.context_keys.contextMatchesRules(expression));
        }
    }
};

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn string(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn groupedFeature(comptime id: []const u8, comptime label: []const u8, comptime name_key: []const u8, comptime name_label: []const u8) features.Descriptor {
    const Renderer = struct {
        fn shouldRender(manifest: std.json.Value) bool {
            return features.contribution(manifest, id) != .null;
        }
        fn render(allocator: std.mem.Allocator, manifest: std.json.Value) ![]u8 {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            const groups = features.contribution(manifest, id);
            if (groups != .object) return allocator.dupe(u8, "");
            var table: features.Table = .{ .allocator = scratch, .headers = &.{ "ID", name_label, "Where" } };
            var iterator = groups.object.iterator();
            while (iterator.next()) |group| for (features.items(group.value_ptr.*)) |entry| {
                try table.append(&.{ features.asString(features.property(entry, "id")), features.asString(features.property(entry, name_key)), group.key_ptr.* });
            };
            if (table.rows.items.len == 0) return allocator.dupe(u8, "");
            table.sort();
            return table.markdown(allocator);
        }
    };
    return .{ .id = id, .label = label, .should_render = Renderer.shouldRender, .render = Renderer.render };
}

pub const containers_feature = groupedFeature("viewsContainers", "View Containers", "title", "Title");
pub const views_feature = groupedFeature("views", "Views", "name", "Name");
