// Port of the portable view-container registry in
// `src/vs/workbench/common/views.ts`.
//
// The registries retain named view and container descriptors, locations and
// registration events. Explicit terminal factories mount their portable views;
// extension-generated containers and view welcome-content registration are
// still unported.
//
// Terminal adaptation: container icons carry an upstream `ThemeIcon` plus the
// terminal fallback/artwork used by the presentation layer, and open commands
// are registered by the workbench command registry rather than by the
// view-container registry.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../base/common/event.zig").Emitter;
const terminal_icon = @import("../../platform/theme/common/iconPresentation.zig");
const severity_mod = @import("../../base/common/severity.zig");

/// Port of `IEditableData` from `src/vs/workbench/common/views.ts`.
///
/// The browser editor passes a validation callback returning an object and a
/// promise-returning finish callback. The terminal keeps the same contract
/// with explicit context pointers: the validation content only needs to stay
/// valid until the callback returns (the inline input copies it), and
/// `on_finish` owns any asynchronous work it starts.
pub const EditableMessage = struct {
    content: []const u8,
    severity: severity_mod.Severity,
};

pub const IEditableData = struct {
    context: *anyopaque,
    validation_message: *const fn (context: *anyopaque, value: []const u8) ?EditableMessage,
    placeholder: ?[]const u8 = null,
    starting_value: ?[]const u8 = null,
    on_finish: *const fn (context: *anyopaque, value: []const u8, success: bool) void,
};

/// Alias matching the concrete Zig payload where no interface keyword exists.
pub const EditableData = IEditableData;

/// Upstream `ViewContainerLocation`. The numeric values match so persisted
/// layout state keeps the same meaning.
pub const ViewContainerLocation = enum(u2) {
    sidebar = 0,
    panel = 1,
    auxiliary_bar = 2,
};

pub fn viewContainerLocationToString(location: ViewContainerLocation) []const u8 {
    return switch (location) {
        .sidebar => "sidebar",
        .panel => "panel",
        .auxiliary_bar => "auxiliarybar",
    };
}

/// A registered view container. `location`, `is_default` and
/// `do_not_register_open_command` are filled in by the registry.
pub const ViewContainer = struct {
    /// Terminal viewlet visibility binding, owned by the registering contribution.
    visibility_key: ?@import("../../platform/contextkey/common/contextkey.zig").IContextKey = null,
    id: []const u8,
    title: []const u8,
    /// Upstream `icon?: ThemeIcon | URI`; the terminal projection carries the
    /// ThemeIcon plus the plain-mode fallback.
    icon: ?terminal_icon.Icon = null,
    hide_if_empty: bool = false,
    /// Explicit factory mounting replaces the upstream constructor descriptor.
    lazy_mount: bool = false,
    /// The terminal search header is itself addressable by the container ID.
    fixed_header_as_view: bool = false,
    order: usize = 0,
    storage_id: ?[]const u8 = null,
    location: ViewContainerLocation = .sidebar,
    is_default: bool = false,
    do_not_register_open_command: bool = false,
};

/// Registration input, mirroring `IViewContainerDescriptor`.
pub const ViewContainerDescriptor = struct {
    /// Terminal viewlet visibility binding, owned by the registering contribution.
    visibility_key: ?@import("../../platform/contextkey/common/contextkey.zig").IContextKey = null,
    id: []const u8,
    title: []const u8,
    icon: ?terminal_icon.Icon = null,
    hide_if_empty: bool = false,
    /// Explicit factory mounting replaces the upstream constructor descriptor.
    lazy_mount: bool = false,
    /// The terminal search header is itself addressable by the container ID.
    fixed_header_as_view: bool = false,
    order: usize = 0,
    storage_id: ?[]const u8 = null,
};

pub const RegisterOptions = struct {
    is_default: bool = false,
    do_not_register_open_command: bool = false,
};

pub const ContainerRegistration = struct {
    container: *const ViewContainer,
    location: ViewContainerLocation,
};

const ui = @import("ui");
const Menu = @import("../../platform/contextview/browser/contextMenuHandler.zig").Menu;
const MenuService = @import("../../platform/actions/common/menuService.zig").MenuService;
const IContext = @import("../../platform/contextkey/common/contextkey.zig").IContext;

pub const ShowActions = enum {
    default,
    always,
    when_expanded,

    pub fn visible(self: ShowActions, expanded: bool, hovered: bool, focused: bool, always_show: bool) bool {
        return self == .always or (expanded and (self == .when_expanded or hovered or focused or always_show));
    }
};

/// Terminal projection of IView. Mounted containers use the same owner
/// for input, rendering and visibility, even when a view changes location.
pub const IView = struct {
    id: []const u8,
    title: []const u8,
    context: *anyopaque,
    /// A contributed pane normally is the view. A lazy owner supplies
    /// the same resolver used by its input listeners.
    get_view: ?*const fn (*anyopaque) ?*anyopaque = null,
    create_view: ?*const fn (*anyopaque) anyerror!void = null,
    mount: ?*const fn (*anyopaque, *ui.Node) anyerror!void = null,
    render_body: *const fn (context: *anyopaque, rect: ui.Rect, focused: bool) anyerror!void,
    set_icon_presenter: ?*const fn (*anyopaque, ?@import("../../platform/theme/common/iconPresentation.zig").IIconPresenter) void = null,
    handle_key: *const fn (context: *anyopaque, event: *ui.KeyEvent) anyerror!bool,
    set_focused: ?*const fn (*anyopaque, bool) void = null,
    set_visible: ?*const fn (*anyopaque, bool) void = null,
    set_body_visible: ?*const fn (*anyopaque, bool) void = null,
    append_secondary_actions: ?*const fn (*anyopaque, *Menu, *MenuService, IContext) anyerror!void = null,
    handle_mouse: *const fn (context: *anyopaque, event: *const ui.MouseEvent, rect: ui.Rect) anyerror!bool,
    pointer_at: ?*const fn (*anyopaque, *const ui.MouseEvent, ui.Rect) ui.Pointer = null,
    clear_hover: ?*const fn (*anyopaque) void = null,
    title_actions: *const fn (context: *anyopaque) []const TitleAction,
    overflow_action_id: ?[]const u8 = null,
    show_actions: ShowActions = .default,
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

/// SyncDescriptor<IView> with the window-scoped owner supplied explicitly.
/// Only the adapter is created here. Its widget can stay lazy until revealed.
pub const ViewFactory = struct {
    context: *anyopaque,
    create: *const fn (*anyopaque) IView,

    pub fn bind(owner: anytype, comptime make: fn (@TypeOf(owner)) IView) ViewFactory {
        return .{ .context = owner, .create = struct {
            fn instantiate(context: *anyopaque) IView {
                return make(@ptrCast(@alignCast(context)));
            }
        }.instantiate };
    }
};

/// Terminal subset of IViewDescriptor. The actual view factory is supplied
/// by its contribution; cell weights and native aliases preserve existing
/// terminal settings/state. Native providers can also set availability directly.
pub const ViewDescriptor = struct {
    ctor_descriptor: ?ViewFactory = null,
    id: []const u8,
    /// Public ID when the stored terminal layout uses a legacy alias.
    view_id: ?[]const u8 = null,
    name: []const u8,
    visible: bool = true,
    available: bool = true,
    when: ?*const @import("../../platform/contextkey/common/contextkey.zig").Expr = null,
    in_container: bool = true,
    can_toggle_visibility: bool = true,
    can_move: bool = true,
    collapsed: bool = false,
    order: usize = 0,
    /// Share of the container body; the terminal splits expanded views by it.
    weight: usize = 20,
    size: ?f64 = null,
};

pub const ViewRegistration = struct {
    container_id: []const u8,
    views: []const ViewDescriptor,
};

/// Port of the view registration and lookup portions of IViewsRegistry.
/// Custom user view moves and workspace state remain in ViewDescriptorService
/// and ViewContainerModel. View welcome-content contributions are not ported.
pub const ViewsRegistry = struct {
    allocator: Allocator,
    entries: std.ArrayList(RegisteredView),
    on_views_registered: Emitter(ViewRegistration),
    on_views_deregistered: Emitter(ViewRegistration),

    pub const RegisteredView = struct { container_id: []const u8, descriptor: ViewDescriptor };

    pub fn init(allocator: Allocator) ViewsRegistry {
        return .{
            .allocator = allocator,
            .entries = .empty,
            .on_views_registered = .init(allocator),
            .on_views_deregistered = .init(allocator),
        };
    }

    pub fn deinit(self: *ViewsRegistry) void {
        self.on_views_registered.deinit();
        self.on_views_deregistered.deinit();
        self.entries.deinit(self.allocator);
    }

    pub fn registerViews(self: *ViewsRegistry, descriptors: []const ViewDescriptor, container_id: []const u8) !void {
        for (descriptors, 0..) |descriptor, index| {
            if (self.getView(descriptor.id) != null) return error.AlreadyRegistered;
            for (descriptors[0..index]) |previous| if (std.mem.eql(u8, previous.id, descriptor.id)) return error.AlreadyRegistered;
        }
        try self.entries.ensureUnusedCapacity(self.allocator, descriptors.len);
        for (descriptors) |descriptor| self.entries.appendAssumeCapacity(.{ .container_id = container_id, .descriptor = descriptor });
        try self.on_views_registered.fire(.{ .container_id = container_id, .views = descriptors });
    }

    pub fn deregisterViews(self: *ViewsRegistry, ids: []const []const u8, container_id: []const u8) !void {
        var removed: std.ArrayList(ViewDescriptor) = .empty;
        defer removed.deinit(self.allocator);
        try removed.ensureUnusedCapacity(self.allocator, ids.len);
        for (ids) |id| {
            for (self.entries.items, 0..) |entry, index| {
                if (!std.mem.eql(u8, entry.container_id, container_id) or !std.mem.eql(u8, entry.descriptor.id, id)) continue;
                removed.appendAssumeCapacity(entry.descriptor);
                _ = self.entries.orderedRemove(index);
                break;
            }
        }
        if (removed.items.len > 0) try self.on_views_deregistered.fire(.{ .container_id = container_id, .views = removed.items });
    }

    pub fn getView(self: *const ViewsRegistry, id: []const u8) ?ViewDescriptor {
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.descriptor.id, id)) return entry.descriptor;
        return null;
    }

    pub fn getViewContainer(self: *const ViewsRegistry, id: []const u8) ?[]const u8 {
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.descriptor.id, id)) return entry.container_id;
        return null;
    }

    pub fn getViews(self: *const ViewsRegistry, container_id: []const u8, allocator: Allocator) ![]ViewDescriptor {
        var result: std.ArrayList(ViewDescriptor) = .empty;
        errdefer result.deinit(allocator);
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.container_id, container_id)) try result.append(allocator, entry.descriptor);
        return result.toOwnedSlice(allocator);
    }
};

/// Port of IViewContainersRegistry, with explicit native view factories.
pub const ViewContainersRegistry = struct {
    allocator: Allocator,
    containers: std.array_list.Managed(*ViewContainer),
    on_did_register: Emitter(ContainerRegistration),
    on_did_deregister: Emitter(ContainerRegistration),

    pub fn init(allocator: Allocator) ViewContainersRegistry {
        return .{
            .allocator = allocator,
            .containers = std.array_list.Managed(*ViewContainer).init(allocator),
            .on_did_register = Emitter(ContainerRegistration).init(allocator),
            .on_did_deregister = Emitter(ContainerRegistration).init(allocator),
        };
    }

    pub fn deinit(self: *ViewContainersRegistry) void {
        for (self.containers.items) |container| self.allocator.destroy(container);
        self.containers.deinit();
        self.on_did_register.deinit();
        self.on_did_deregister.deinit();
    }

    /// Registers a container at `location`. Returns the existing container
    /// when one with the same id is already registered, like upstream.
    pub fn register(
        self: *ViewContainersRegistry,
        descriptor: ViewContainerDescriptor,
        location: ViewContainerLocation,
        options: RegisterOptions,
    ) !*const ViewContainer {
        if (self.get(descriptor.id)) |existing| return existing;

        const container = try self.allocator.create(ViewContainer);
        errdefer self.allocator.destroy(container);
        container.* = .{
            .id = descriptor.id,
            .title = descriptor.title,
            .icon = descriptor.icon,
            .hide_if_empty = descriptor.hide_if_empty,
            .visibility_key = descriptor.visibility_key,
            .lazy_mount = descriptor.lazy_mount,
            .fixed_header_as_view = descriptor.fixed_header_as_view,
            .order = descriptor.order,
            .storage_id = descriptor.storage_id,
            .location = location,
            .is_default = options.is_default,
            .do_not_register_open_command = options.do_not_register_open_command,
        };
        try self.containers.append(container);
        try self.on_did_register.fire(.{ .container = container, .location = location });
        return container;
    }

    pub fn deregister(self: *ViewContainersRegistry, id: []const u8) !void {
        for (self.containers.items, 0..) |container, index| {
            if (!std.mem.eql(u8, container.id, id)) continue;
            _ = self.containers.orderedRemove(index);
            const registration = ContainerRegistration{
                .container = container,
                .location = container.location,
            };
            // Listeners may inspect the registration, so fire before freeing.
            try self.on_did_deregister.fire(registration);
            self.allocator.destroy(container);
            return;
        }
    }

    pub fn get(self: *const ViewContainersRegistry, id: []const u8) ?*const ViewContainer {
        for (self.containers.items) |container| {
            if (std.mem.eql(u8, container.id, id)) return container;
        }
        return null;
    }

    /// All registered containers in registration order.
    pub fn all(self: *const ViewContainersRegistry, allocator: Allocator) ![]*const ViewContainer {
        return allocator.dupe(*const ViewContainer, self.containers.items);
    }

    /// Containers registered at `location`, in registration order.
    pub fn getAll(self: *const ViewContainersRegistry, location: ViewContainerLocation, allocator: Allocator) ![]*const ViewContainer {
        var result = std.array_list.Managed(*const ViewContainer).init(allocator);
        errdefer result.deinit();
        for (self.containers.items) |container| {
            if (container.location == location) try result.append(container);
        }
        return result.toOwnedSlice();
    }

    pub fn getViewContainerLocation(self: *const ViewContainersRegistry, id: []const u8) ?ViewContainerLocation {
        const container = self.get(id) orelse return null;
        return container.location;
    }
};

/// Orders containers like the pane composite bar: `order`, then registration
/// order for equal orders.
pub fn sortByOrder(containers: []*const ViewContainer) void {
    std.sort.insertion(*const ViewContainer, containers, {}, struct {
        fn lessThan(_: void, a: *const ViewContainer, b: *const ViewContainer) bool {
            return a.order < b.order;
        }
    }.lessThan);
}

/// A single-cell title action, shared by the panel/side-bar titles and the
/// collapsible view headers. Port of the terminal projection of `IAction`.
pub const TitleAction = struct {
    id: []const u8,
    label: []const u8,
    /// Transitional single-cell fallback for actions that still register a
    /// literal glyph instead of a `ThemeIcon`.
    glyph: u21 = 0,
    /// Upstream action icon plus the terminal plain fallback. Renderers prefer
    /// this over `glyph`.
    icon: ?terminal_icon.Icon = null,
    enabled: bool = true,
    /// Render the label after the glyph (the Graph reference picker does).
    show_label: bool = false,
    label_max_width: ?usize = null,
    /// Upstream secondary actions collapse into the toolbar overflow menu. The
    /// terminal paints them after the primary actions; there is no overflow.
    secondary: bool = false,
};

test "views: registration, location and duplicate handling" {
    const allocator = std.testing.allocator;
    var registry = ViewContainersRegistry.init(allocator);
    defer registry.deinit();

    var registered: usize = 0;
    const Listener = struct {
        fn onRegister(_: ContainerRegistration, ctx: *usize) anyerror!void {
            ctx.* += 1;
        }
    };
    _ = try registry.on_did_register.listen(&registered, Listener.onRegister);

    const terminal = try registry.register(.{
        .id = "terminal",
        .title = "Terminal",
        .icon = terminal_icon.codicon(.{ .id = "terminal" }, ">"),
        .hide_if_empty = true,
        .order = 3,
    }, .panel, .{ .is_default = true });
    try std.testing.expectEqual(ViewContainerLocation.panel, terminal.location);
    try std.testing.expect(terminal.is_default);
    try std.testing.expectEqual(@as(usize, 1), registered);

    const duplicate = try registry.register(.{ .id = "terminal", .title = "Other" }, .sidebar, .{});
    try std.testing.expect(duplicate == terminal);
    try std.testing.expectEqual(@as(usize, 1), registered);
    try std.testing.expectEqual(ViewContainerLocation.panel, duplicate.location);

    const problems = try registry.register(.{
        .id = "workbench.panel.markers",
        .title = "Problems",
        .icon = .{ .theme_icon = .{ .id = "warning" }, .fallback = "!" },
        .hide_if_empty = true,
        .order = 0,
    }, .panel, .{});
    const panel_containers = try registry.getAll(.panel, allocator);
    defer allocator.free(panel_containers);
    try std.testing.expectEqual(@as(usize, 2), panel_containers.len);
    sortByOrder(panel_containers);
    try std.testing.expectEqualStrings(problems.id, panel_containers[0].id);
    try std.testing.expectEqualStrings(terminal.id, panel_containers[1].id);

    try std.testing.expectEqual(@as(?ViewContainerLocation, .panel), registry.getViewContainerLocation("workbench.panel.markers"));
    try registry.deregister("workbench.panel.markers");
    try std.testing.expect(registry.get("workbench.panel.markers") == null);
    try std.testing.expectEqualStrings("panel", viewContainerLocationToString(.panel));
}
