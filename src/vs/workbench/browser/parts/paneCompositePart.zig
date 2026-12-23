// Port of the portable composite state in
// `src/vs/workbench/browser/parts/compositePart.ts` and
// `src/vs/workbench/browser/parts/paneCompositePart.ts`.
//
// `AbstractPaneCompositePart` extends `CompositePart`: it owns a composite bar
// (`workbench.contributions.panels` / `workbench.contributions.viewlets`), the
// pane composite registry, the title area and the composite lifecycle. The
// browser classes also build DOM containers, toolbars, menus, progress
// indicators and drag-and-drop. The terminal keeps the portable state here:
// the descriptor list, the composite bar model, the active/last-active
// composite, the title label, the title toolbar actions and the composite bar
// position. The part subclasses (`sidebarPart.zig`, `panel/panelPart.zig`)
// own their visibility, size and title view.
//
// Terminal adaptation: this file merges the two upstream classes because the
// terminal registers factories and retained DOM bodies together. Method names and
// ordering stay upstream-shaped (`updateTitle`, `onTitleAreaUpdate`,
// `hideActiveComposite`, `updateCompositeBar`). Opening a composite reveals the
// part before opening the body. A reentrant request from synchronous layout
// shares the outer reveal rather than awaiting the browser's DeferredPromise.

const std = @import("std");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const Part = @import("../part.zig").Part;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const composite_bar = @import("./compositeBar.zig");
const views = @import("../../common/views.zig");
const terminal_icon = @import("../../../platform/theme/common/iconPresentation.zig");

/// Cell bounds and theme for CompositePart.layout. The composite owns its
/// subtree. The part owns the surrounding title and optional placeholder.
pub const CompositeLayout = struct {
    content: ui.Rect,
    /// A panel toolbar shares a row with the composite titles.
    title: ?struct { rect: ui.Rect, end: usize, actions_start: usize } = null,
    focused: bool,
    palette: ?*const @import("../themeColors.zig").ThemeColors,
    cell_borders: bool = false,
    border_capabilities: ui.cell_border.Capabilities = .{},

    pub fn color(self: CompositeLayout, id: []const u8, fallback: [3]u8) ui.Color {
        if (self.palette) |palette| return palette.color(id, fallback);
        return .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
    }
};

/// CompositePart.showComposite creates a registered body on first show. Resolve
/// the live slot on every transition since some views are lazy or replaced.
/// A hidden composite keeps its subtree and listeners. Only native surfaces
/// such as the terminal need an explicit unmount when detached.
pub const CompositeBody = struct {
    context: *anyopaque,
    single_view: ?SingleView = null,
    dispose: ?*const fn (*anyopaque) void = null,
    /// A single view can merge its title actions into the composite bar.
    title_menu_id: ?@import("../../../platform/actions/common/actions.zig").MenuId = null,
    /// Port of `FilterViewPane.getFilterWidget` / `shouldShowFilterInHeader`:
    /// the merged view supplies the filter control for the title toolbar.
    header_filter: ?HeaderFilter = null,
    mount: ?*const fn (*anyopaque, *ui.Node) anyerror!void = null,
    unmount: ?*const fn (*anyopaque) void = null,
    /// Retained controls receive geometry when shown, resized or restyled.
    layout_controls: ?*const fn (*anyopaque, *ui.Node, ui.Rect, CompositeLayout) void = null,
    /// The remaining terminal rows still present on the mounted part.
    layout: ?*const fn (*anyopaque, *ui.Node, CompositeLayout) anyerror!bool = null,
    focus: ?*const fn (*anyopaque) void = null,
    set_focused: ?*const fn (*anyopaque, bool) void = null,
    toolbar_width: ?*const fn (*anyopaque, ui.Rect) usize = null,
    /// Native controls can have separate focus targets for tabs, panes and
    /// toolbar buttons. They choose which presses transfer keyboard focus.
    handles_pointer_focus: bool = false,

    pub const HeaderFilter = struct {
        context: *anyopaque,
        widget: *const fn (*anyopaque) ?*@import("./views/viewFilter.zig").FilterWidget,
        should_show: *const fn (*anyopaque) bool,
    };

    /// The merged single-view body supplies the same live view to layout
    /// and IViewsService. Lazy factories may populate the slot during mount.
    pub const SingleView = struct {
        visible: bool = false,
        set_visible: ?*const fn (*anyopaque, bool) void = null,
        id: []const u8,
        context: *anyopaque,
        get: *const fn (*anyopaque) ?*anyopaque,

        pub fn from(comptime T: type, slot: *?T) SingleView {
            return .{ .id = T.ID, .context = slot, .get = struct {
                fn resolve(context: *anyopaque) ?*anyopaque {
                    const value: *?T = @ptrCast(@alignCast(context));
                    return if (value.*) |*view| view else null;
                }
            }.resolve };
        }
    };

    fn hasView(self: CompositeBody) bool {
        if (self.single_view) |view| return view.get(view.context) != null;
        return true;
    }

    pub fn viewSlot(comptime T: type, slot: *?T) CompositeBody {
        const Adapter = struct {
            fn setFocused(context: *anyopaque, focused: bool) void {
                const value: *?T = @ptrCast(@alignCast(context));
                if (value.*) |*view| view.setFocus(focused);
            }

            fn show(context: *anyopaque, parent: *ui.Node) !void {
                const value: *?T = @ptrCast(@alignCast(context));
                if (value.*) |*view| try view.mount(parent);
            }

            fn focus(context: *anyopaque) void {
                const value: *?T = @ptrCast(@alignCast(context));
                if (value.*) |*view| view.focus();
            }

            fn layout(context: *anyopaque, _: *ui.Node, options: CompositeLayout) !bool {
                const value: *?T = @ptrCast(@alignCast(context));
                const view = if (value.*) |*v| v else return false;
                view.render(options.content, options.focused, options.palette);
                return true;
            }

            fn headerWidget(context: *anyopaque) ?*@import("./views/viewFilter.zig").FilterWidget {
                const value: *?T = @ptrCast(@alignCast(context));
                if (value.*) |*view| return view.headerFilterWidget();
                return null;
            }

            fn headerShouldShow(context: *anyopaque) bool {
                const value: *?T = @ptrCast(@alignCast(context));
                return if (value.*) |*view| view.shouldShowFilterInHeader() else false;
            }
        };
        const has_header_filter = @hasDecl(T, "headerFilterWidget") and @hasDecl(T, "shouldShowFilterInHeader");
        return .{
            .context = slot,
            .mount = Adapter.show,
            .single_view = .from(T, slot),
            .focus = if (@hasDecl(T, "focus")) Adapter.focus else null,
            .set_focused = if (@hasDecl(T, "setFocus")) Adapter.setFocused else null,
            .layout = Adapter.layout,
            .title_menu_id = if (@hasDecl(T, "title_menu_id")) T.title_menu_id else null,
            .header_filter = if (has_header_filter) .{ .context = slot, .widget = Adapter.headerWidget, .should_show = Adapter.headerShouldShow } else null,
        };
    }
};

pub const PaneCompositeDescriptor = struct {
    /// Terminal equivalent of the registry constructor descriptor. Its
    /// owner registers the composite body on the first successful open.
    pub const Factory = struct {
        context: *anyopaque,
        create: *const fn (*anyopaque) anyerror!void,
    };

    factory: ?Factory = null,
    visibility_key: ?contextkey.IContextKey = null,
    id: []const u8,
    name: []const u8,
    order: usize = 0,
    /// Upstream container icon, carrying the terminal plain-mode fallback.
    icon: ?terminal_icon.Icon = null,
};

/// Port of `CompositeBarPosition`: where the pane composite bar lives when the
/// part shows it. `title` is the side bar title area, `top`/`bottom` are the
/// header/footer areas the activity bar takes over when it moves into the side
/// bar.
pub const CompositeBarPosition = enum { top, title, bottom };

/// Terminal projection of a title toolbar action; shared with the collapsible
/// view headers.
pub const TitleAction = views.TitleAction;

/// Port of `ICompositeTitleLabel`: the shared title label and the keybinding
/// label upstream shows in its tooltip.
pub const TitleLabel = struct {
    title: []const u8 = "",
    keybinding: ?[]const u8 = null,
};

pub const OpenEvent = struct {
    id: []const u8,
    focus: bool,
};

/// Port of `IPaneCompositePart`. The generic parameter of the browser class is
/// dropped: a composite is a registered container, painted by the TUI.
/// Keep title and pane event subscriptions tied to the registered
/// container, including containers moved between parts.
pub const ContainerRegistration = struct {
    container: *@import("views/viewPaneContainer.zig").ViewPaneContainer,
    title_listener: @import("../../../base/common/event.zig").SignalSubscription,
    visibility_listener: usize,
    focus_listener: usize,

    pub fn init(part: *PaneCompositePart, container: *@import("views/viewPaneContainer.zig").ViewPaneContainer, owner: anytype, comptime titleChanged: fn (@TypeOf(owner)) anyerror!void) !ContainerRegistration {
        const title = try container.on_title_area_update.listenSignal(owner, titleChanged);
        errdefer title.dispose();
        const focus = try container.on_did_change_view_focus.listen(part, onFocusChanged);
        errdefer container.on_did_change_view_focus.unlisten(focus);
        return .{
            .container = container,
            .title_listener = title,
            .focus_listener = focus,
            .visibility_listener = try container.on_did_change_view_visibility.listen(part, onVisibilityChanged),
        };
    }

    fn onFocusChanged(change: @import("../../services/views/common/viewsService.zig").ViewFocusChange, part: *PaneCompositePart) !void {
        try part.on_did_change_view_focus.fire(change);
    }

    fn onVisibilityChanged(change: @import("../../services/views/common/viewsService.zig").ViewVisibilityChange, part: *PaneCompositePart) !void {
        try part.on_did_change_view_visibility.fire(change);
    }

    pub fn dispose(self: ContainerRegistration) void {
        self.container.on_did_change_view_focus.unlisten(self.focus_listener);
        self.container.on_did_change_view_visibility.unlisten(self.visibility_listener);
        self.title_listener.dispose();
    }
};

const contextkey = @import("../../../platform/contextkey/common/contextkey.zig");

pub const PaneCompositePart = struct {
    active_pane_context_key: ?contextkey.IContextKey = null,
    pane_focus_context_key: ?contextkey.IContextKey = null,
    allocator: Allocator,
    registry_id: []const u8,
    part_id: []const u8,
    location: views.ViewContainerLocation,
    pane_composites: std.ArrayList(PaneCompositeDescriptor),
    bar: composite_bar.CompositeBarModel,
    /// Layout visibility of the owning part, like
    /// `layoutService.isVisible(partId)` upstream.
    visible: bool = false,
    block_opening: bool = false,
    /// `ICompositePartOptions.hasTitle` / `trailingSeparator`.
    has_title: bool = true,
    trailing_separator: bool = false,
    /// `CompositePart.activeComposite` / `lastActiveCompositeId`.
    active_id: ?[]const u8 = null,
    /// Logical focus survives overlays and a preserveFocus reveal. Like
    /// active_id this borrows its registered descriptor until removal.
    focused_id: ?[]const u8 = null,
    // CompositePart.showComposite creates the content container once, then
    // detaches it on hide without disposing its view or losing its state.
    content_area: ?*ui.Node = null,
    bodies: std.StringHashMapUnmanaged(CompositeBody) = .empty,
    placement: ?Placement = null,
    composite_containers: std.StringHashMapUnmanaged(*ui.Node) = .empty,
    last_active_id: ?[]const u8 = null,
    title_label: TitleLabel = .{},
    /// `CompositePart.collectCompositeActions` result.
    primary_actions: std.ArrayList(TitleAction),
    secondary_actions: std.ArrayList(TitleAction),
    /// Upstream toggles the `has-actions` class on the title area.
    has_actions: bool = false,
    /// `AbstractPaneCompositePart.compositeBarPosition`: `null` while the part
    /// does not host the composite bar.
    composite_bar_position: ?CompositeBarPosition = null,
    on_did_change_view_focus: @import("../../services/views/common/viewsService.zig").ViewFocusEmitter,
    on_did_change_view_visibility: @import("../../services/views/common/viewsService.zig").ViewVisibilityEmitter,
    on_did_pane_composite_open: Emitter(OpenEvent),
    on_did_pane_composite_close: Emitter([]const u8),
    on_did_change: Emitter(void),

    pub fn init(
        allocator: Allocator,
        registry_id: []const u8,
        part_id: []const u8,
        location: views.ViewContainerLocation,
    ) PaneCompositePart {
        return .{
            .allocator = allocator,
            .registry_id = registry_id,
            .part_id = part_id,
            .location = location,
            .pane_composites = .empty,
            .bar = composite_bar.CompositeBarModel.init(allocator),
            .primary_actions = .empty,
            .secondary_actions = .empty,
            .on_did_change_view_focus = .init(allocator),
            .on_did_change_view_visibility = .init(allocator),
            .on_did_pane_composite_open = Emitter(OpenEvent).init(allocator),
            .on_did_pane_composite_close = Emitter([]const u8).init(allocator),
            .on_did_change = Emitter(void).init(allocator),
        };
    }

    pub fn createContentArea(self: *PaneCompositePart, parent: *ui.Node) !*ui.Node {
        const content = try parent.appendChild(try parent.ownerDocument().createElement(.div));
        content.setPointerEvents(false);
        try content.setStyle(.{
            .position = .absolute,
            .top = .{ .cells = 0 },
            .left = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
        });
        self.content_area = content;
        if (self.active_id) |id| {
            try self.showComposite(id);
            self.setBodyVisible(self.visible);
            self.updateComposite();
        }
        return content;
    }

    /// Single-view equivalent of ViewPaneContainer.createView. The
    /// contribution supplies typed constructor arguments. Keep the view
    /// through switches and release it when the registration goes away.
    pub fn registerSingleView(self: *PaneCompositePart, id: []const u8, comptime View: type, instantiation: *@import("../../../platform/instantiation/common/instantiationService.zig").InstantiationService, options: View.Options) !void {
        const Factory = struct {
            allocator: Allocator,
            service: @TypeOf(instantiation),
            options: View.Options,
            slot: ?View = null,

            fn fromSlot(context: *anyopaque) *@This() {
                const slot: *?View = @ptrCast(@alignCast(context));
                return @fieldParentPtr("slot", slot);
            }

            fn mount(context: *anyopaque, parent: *ui.Node) !void {
                const factory = fromSlot(context);
                if (factory.slot == null) {
                    factory.slot = @as(View, undefined);
                    errdefer factory.slot = null;
                    try factory.service.invokeFunction(View.createView, .{ &factory.slot.?, factory.options });
                    errdefer factory.slot.?.deinit();
                    try factory.slot.?.mount(parent);
                    return;
                }
                try factory.slot.?.mount(parent);
            }

            fn dispose(context: *anyopaque) void {
                const factory = fromSlot(context);
                if (factory.slot) |*view| view.deinit();
                factory.allocator.destroy(factory);
            }
        };
        const factory = try self.allocator.create(Factory);
        factory.* = .{ .allocator = self.allocator, .service = instantiation, .options = options };
        errdefer Factory.dispose(&factory.slot);
        var body = CompositeBody.viewSlot(View, &factory.slot);
        body.mount = Factory.mount;
        body.dispose = Factory.dispose;
        try self.registerBody(id, body);
    }

    pub fn registerBody(self: *PaneCompositePart, id: []const u8, body: CompositeBody) !void {
        // View registrations may precede their activity descriptors.
        if (self.bodies.contains(id)) return error.DuplicateCompositeBody;
        try self.bodies.putNoClobber(self.allocator, id, body);
        errdefer _ = self.bodies.remove(id);
        if (self.active_id) |active| if (std.mem.eql(u8, id, active)) {
            if (self.activeContainer()) |parent| if (body.mount) |mount| try mount(body.context, parent);
            self.setBodyVisible(self.visible);
            self.onBodyChanged(id);
        };
    }

    pub fn registerViewPaneContainer(self: *PaneCompositePart, container: *@import("views/viewPaneContainer.zig").ViewPaneContainer) !void {
        try self.registerBody(container.model.container.id, .{
            .context = container,
            .mount = struct {
                fn create(context: *anyopaque, parent: *ui.Node) !void {
                    const view: *@import("views/viewPaneContainer.zig").ViewPaneContainer = @ptrCast(@alignCast(context));
                    try view.create(parent);
                }
            }.create,
            .layout = struct {
                fn layout(context: *anyopaque, _: *ui.Node, options: CompositeLayout) !bool {
                    const view: *@import("views/viewPaneContainer.zig").ViewPaneContainer = @ptrCast(@alignCast(context));
                    view.native_outline = options.cell_borders and options.border_capabilities.has(.rect);
                    try view.render(options.content, options.focused, options.palette);
                    return true;
                }
            }.layout,
        });
    }

    const Placement = struct {
        part: *Part,
        options: CompositeLayout,
        label: ?*const fn ([]const u8) []const u8,
    };

    /// CompositePart.layout and showComposite share the last content size.
    /// A registered descriptor without a live terminal body keeps its label.
    pub fn layoutComposite(self: *PaneCompositePart, part: *Part, options: ?CompositeLayout, label: ?*const fn ([]const u8) []const u8) void {
        const placement = options orelse {
            self.placement = null;
            return part.hidePlaceholder();
        };
        self.placement = .{ .part = part, .options = placement, .label = label };
        self.updateComposite();
    }

    fn updateComposite(self: *PaneCompositePart) void {
        const placement = self.placement orelse return;
        const part = placement.part;
        const options = placement.options;
        if (!self.visible) return part.hidePlaceholder();
        if (self.activeBody()) |body| {
            if (body.layout != null and body.hasView()) {
                part.hidePlaceholder();
                if (body.layout_controls) |layout| layout(body.context, self.activeContainer() orelse return, part.bounds orelse return, options);
                return;
            }
        }
        const text = if (placement.label) |label| label(self.active_id orelse "") else "Nothing to show here";
        part.renderPlaceholder(options.content, text, options.color("sideBar.foreground", .{ 190, 190, 190 }), options.color("sideBar.background", .{ 30, 30, 33 })) catch {};
    }

    pub fn activeBody(self: *const PaneCompositePart) ?CompositeBody {
        return self.bodies.get(self.active_id orelse return null);
    }

    pub fn activeToolbarWidth(self: *const PaneCompositePart, rect: ui.Rect) usize {
        const body = self.activeBody() orelse return 0;
        const measure = body.toolbar_width orelse return 0;
        return measure(body.context, rect);
    }

    pub fn layoutActiveComposite(self: *const PaneCompositePart, options: CompositeLayout) !bool {
        const body = self.activeBody() orelse return false;
        const layout = body.layout orelse return false;
        return layout(body.context, self.activeContainer() orelse return false, options);
    }

    /// A merged single-view composite has no separate ViewPaneContainer.
    /// Publish its body transitions at the same boundary as expanded panes.
    pub fn setBodyVisible(self: *PaneCompositePart, visible: bool) void {
        const body = self.bodies.getPtr(self.active_id orelse return) orelse return;
        self.changeViewVisibility(body, visible);
    }

    fn changeViewVisibility(self: *PaneCompositePart, body: *CompositeBody, visible: bool) void {
        const view = if (body.single_view) |*view| view else return;
        if (visible == view.visible or (visible and !body.hasView())) return;
        view.visible = visible;
        if (view.set_visible) |set| set(view.context, visible);
        // A view can hide its owner part while initializing (for example
        // terminal hideOnStartup). The nested transition already published
        // the current state.
        if (view.visible != visible) return;
        self.on_did_change_view_visibility.fire(.{ .id = view.id, .visible = visible }) catch {};
    }

    pub fn setBodyFocused(self: *PaneCompositePart, focused: bool) void {
        const body = self.activeBody() orelse return;
        if (body.set_focused) |set| set(body.context, focused);
        if (body.single_view) |view| {
            if (body.hasView()) self.on_did_change_view_focus.fire(.{ .id = view.id, .focused = focused }) catch {};
        }
    }

    /// AbstractPaneCompositePart.onDidOpen/onDidClose and trackFocus.
    /// Hidden terminal composites retain their target for preserveFocus.
    pub fn bindContextKeys(self: *PaneCompositePart, keys: contextkey.IContextKeyService, active: []const u8, focus: []const u8) !void {
        self.active_pane_context_key = try keys.createKey(active, .{ .string = "" });
        self.pane_focus_context_key = try keys.createKey(focus, .{ .boolean = false });
        self.updatePaneContext();
    }

    fn setCompositeVisible(self: *PaneCompositePart, visible: bool) void {
        const descriptor = self.getPaneComposite(self.active_id orelse return) orelse return;
        if (descriptor.visibility_key) |key| key.set(.{ .boolean = visible });
    }

    fn updatePaneContext(self: *PaneCompositePart) void {
        if (self.active_pane_context_key) |key| key.set(.{ .string = if (self.visible) self.active_id orelse "" else "" });
        if (self.pane_focus_context_key) |key| key.set(.{ .boolean = self.visible and self.activeCompositeFocused() });
    }

    pub fn setFocusTarget(self: *PaneCompositePart, focused: bool) void {
        self.focused_id = if (focused) self.active_id else null;
        self.updatePaneContext();
    }

    pub fn activeCompositeFocused(self: *const PaneCompositePart) bool {
        const id = self.active_id orelse return false;
        return std.mem.eql(u8, self.focused_id orelse return false, id);
    }

    pub fn focusActiveComposite(self: *PaneCompositePart) void {
        self.setFocusTarget(true);
        const body = self.activeBody() orelse return;
        if (body.focus) |focus| return focus(body.context);
        self.focusBody();
    }

    /// A mounted view with no dedicated focus method receives focus on its
    /// body, without replacing the focused child of an already open view.
    pub fn focusBody(self: *const PaneCompositePart) void {
        const parent = self.activeContainer() orelse return;
        if (parent.contains(parent.ownerDocument().focusedElement())) return;
        const target = parent.firstChild() orelse parent;
        _ = @import("../../../base/browser/ui/viewBody.zig").ViewBody.focusElement(target);
    }

    pub fn unregisterBody(self: *PaneCompositePart, id: []const u8) void {
        var entry = self.bodies.fetchRemove(id) orelse return;
        if (entry.value.single_view) |view| {
            self.on_did_change_view_focus.fire(.{ .id = view.id, .focused = false }) catch {};
        }
        self.changeViewVisibility(&entry.value, false);
        if (entry.value.unmount) |unmount| unmount(entry.value.context);
        if (entry.value.dispose) |dispose| dispose(entry.value.context);
        self.onBodyChanged(id);
    }

    /// The active descriptor can outlive its body, or open before a lazy
    /// service attaches. Both transitions affect the empty message.
    pub fn onBodyChanged(self: *PaneCompositePart, id: []const u8) void {
        const active = self.active_id orelse return;
        if (!std.mem.eql(u8, active, id)) return;
        if (self.activeBody()) |body| {
            if (body.single_view != null) self.setBodyVisible(self.visible and body.hasView());
        }
        self.updateComposite();
        if (self.placement) |placement| {
            if (placement.part.ui_window) |window| window.requestPresentation();
        }
    }

    fn showComposite(self: *PaneCompositePart, id: []const u8) !void {
        const parent = self.content_area orelse return;
        const node = self.composite_containers.get(id) orelse blk: {
            const child = try parent.ownerDocument().createElement(.div);
            errdefer child.remove();
            child.setPointerEvents(false);
            try child.setAttribute("id", id);
            try child.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
            });
            try self.composite_containers.put(self.allocator, child.getAttribute("id").?, child);
            break :blk child.retain();
        };
        _ = try parent.appendChild(node);
        errdefer node.remove();
        if (self.bodies.get(id)) |body| if (body.mount) |mount| try mount(body.context, node);
    }

    pub fn activeContainer(self: *const PaneCompositePart) ?*ui.Node {
        return self.composite_containers.get(self.active_id orelse return null);
    }

    /// CompositePart.dispose runs while services borrowed by views are
    /// still live. Detach the registrations before disposal can reenter
    /// the part. Shutdown has no replacement view or placeholder to draw.
    pub fn disposeComposites(self: *PaneCompositePart) void {
        self.placement = null;
        var registrations = self.bodies;
        self.bodies = .empty;
        defer registrations.deinit(self.allocator);
        var bodies = registrations.valueIterator();
        while (bodies.next()) |body| if (body.dispose) |dispose| dispose(body.context);
    }

    pub fn deinit(self: *PaneCompositePart) void {
        self.disposeComposites();
        var containers = self.composite_containers.valueIterator();
        while (containers.next()) |node| {
            node.*.remove();
            node.*.release();
        }
        self.composite_containers.deinit(self.allocator);
        self.on_did_change.deinit();
        self.on_did_change_view_focus.deinit();
        self.on_did_change_view_visibility.deinit();
        self.on_did_pane_composite_open.deinit();
        self.on_did_pane_composite_close.deinit();
        self.secondary_actions.deinit(self.allocator);
        self.primary_actions.deinit(self.allocator);
        self.bar.deinit();
        self.pane_composites.deinit(self.allocator);
    }

    /// Registers a composite in the part and in its composite bar.
    pub fn addPaneComposite(self: *PaneCompositePart, descriptor: PaneCompositeDescriptor) !void {
        for (self.pane_composites.items, 0..) |*existing, index| {
            if (std.mem.eql(u8, existing.id, descriptor.id)) {
                if (self.active_id) |id| {
                    if (std.mem.eql(u8, id, descriptor.id)) self.active_id = descriptor.id;
                }
                if (self.focused_id) |id| {
                    if (std.mem.eql(u8, id, descriptor.id)) self.focused_id = descriptor.id;
                }
                if (self.last_active_id) |id| {
                    if (std.mem.eql(u8, id, descriptor.id)) self.last_active_id = descriptor.id;
                }
                if (existing.visibility_key) |key| key.reset();
                existing.* = descriptor;
                if (self.active_id) |active| if (std.mem.eql(u8, active, descriptor.id)) self.setCompositeVisible(self.visible);
                _ = index;
                _ = try self.bar.add(descriptor.id, descriptor.name, descriptor.order, null);
                try self.on_did_change.fire({});
                return;
            }
        }
        try self.pane_composites.append(self.allocator, descriptor);
        _ = try self.bar.add(descriptor.id, descriptor.name, descriptor.order, null);
        try self.on_did_change.fire({});
    }

    /// Port of the `registry.onDidDeregister` listener: when the active
    /// composite disappears, open the first remaining visible composite, or
    /// hide the part when there is none left.
    pub fn removePaneComposite(self: *PaneCompositePart, id: []const u8) !void {
        for (self.pane_composites.items, 0..) |descriptor, index| {
            if (!std.mem.eql(u8, descriptor.id, id)) continue;
            if (self.focused_id) |focused| {
                if (std.mem.eql(u8, focused, id)) self.focused_id = null;
            }
            if (self.last_active_id) |last| {
                if (std.mem.eql(u8, last, id)) self.last_active_id = null;
            }
            self.unregisterBody(id);
            if (self.composite_containers.fetchRemove(id)) |entry| {
                entry.value.remove();
                entry.value.release();
            }
            if (descriptor.visibility_key) |key| key.reset();
            _ = self.pane_composites.orderedRemove(index);
            _ = self.bar.remove(id);
            if (self.active_id != null and std.mem.eql(u8, self.active_id.?, id)) {
                self.active_id = null;
                self.updatePaneContext();
                if (self.firstVisibleCompositeId()) |next| {
                    _ = try self.openPaneComposite(next, false);
                } else {
                    self.visible = false;
                    self.updateComposite();
                }
            }
            try self.on_did_change.fire({});
            return;
        }
    }

    pub fn registerCompositeFactory(self: *PaneCompositePart, id: []const u8, factory: PaneCompositeDescriptor.Factory) !void {
        for (self.pane_composites.items) |*descriptor| {
            if (!std.mem.eql(u8, descriptor.id, id)) continue;
            if (descriptor.factory != null) return error.DuplicateCompositeFactory;
            descriptor.factory = factory;
            return;
        }
        return error.UnregisteredContainer;
    }

    pub fn unregisterCompositeFactory(self: *PaneCompositePart, id: []const u8) void {
        for (self.pane_composites.items) |*descriptor| {
            if (std.mem.eql(u8, descriptor.id, id)) {
                descriptor.factory = null;
                return;
            }
        }
    }

    fn createComposite(self: *PaneCompositePart, descriptor: PaneCompositeDescriptor) !void {
        const factory = descriptor.factory orelse return;
        if (self.bodies.contains(descriptor.id)) return;
        try factory.create(factory.context);
    }

    pub fn getPaneComposite(self: *const PaneCompositePart, id: []const u8) ?PaneCompositeDescriptor {
        for (self.pane_composites.items) |descriptor| {
            if (std.mem.eql(u8, descriptor.id, id)) return descriptor;
        }
        return null;
    }

    /// Composites sorted by descriptor `order`, like upstream.
    pub fn getPaneComposites(self: *const PaneCompositePart, allocator: Allocator) ![]PaneCompositeDescriptor {
        const result = try allocator.dupe(PaneCompositeDescriptor, self.pane_composites.items);
        std.sort.insertion(PaneCompositeDescriptor, result, {}, struct {
            fn lessThan(_: void, a: PaneCompositeDescriptor, b: PaneCompositeDescriptor) bool {
                return a.order < b.order;
            }
        }.lessThan);
        return result;
    }

    /// Hides or shows a composite in the composite bar.
    pub fn setPaneCompositeVisible(self: *PaneCompositePart, id: []const u8, visible: bool) !bool {
        const changed = if (visible)
            self.bar.show(id)
        else
            self.bar.hide(id);
        if (changed) try self.on_did_change.fire({});
        return changed;
    }

    pub fn hidePaneComposite(self: *PaneCompositePart, id: []const u8) !bool {
        return self.setPaneCompositeVisible(id, false);
    }

    /// First half of doOpenPaneComposite. Layout may try to restore the
    /// previous composite while showing this part. Only the outer caller
    /// should mount or focus a body.
    pub fn reveal(self: *PaneCompositePart, layout: @import("../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService) !bool {
        if (self.block_opening) return false;
        const part: @import("../../services/layout/browser/layoutService.zig").Parts = switch (self.location) {
            .sidebar => .sidebar,
            .panel => .panel,
            .auxiliary_bar => return false,
        };
        if (!layout.isVisible(part)) {
            self.block_opening = true;
            defer self.block_opening = false;
            try layout.setPartHidden(false, part);
        }
        return true;
    }

    /// Opens (activates) `id`, like `AbstractPaneCompositePart.openPaneComposite`.
    /// An active composite only receives focus; any other composite hides the
    /// current one first, which fires the close event exactly like
    /// `CompositePart.doOpenComposite`.
    pub fn openPaneComposite(self: *PaneCompositePart, id: []const u8, focus: bool) !?PaneCompositeDescriptor {
        const descriptor = self.getPaneComposite(id) orelse return null;
        // An explicit open re-shows a `hideIfEmpty` composite in the bar.
        _ = try self.bar.add(descriptor.id, descriptor.name, descriptor.order, null);
        if (self.active_id) |current| {
            if (std.mem.eql(u8, current, id)) {
                // Workspace replacement can release the view while keeping
                // the active composite and its retained container.
                try self.createComposite(descriptor);
                if (self.activeBody()) |body| {
                    if (body.single_view != null and !body.hasView()) {
                        if (body.mount) |mount| if (self.activeContainer()) |parent| try mount(body.context, parent);
                    }
                }
                self.visible = true;
                self.setCompositeVisible(true);
                self.updatePaneContext();
                self.updateComposite();
                if (focus) self.focusActiveComposite();
                return descriptor;
            }
            _ = try self.hideActiveComposite();
        }

        // `CompositePart.doOpenComposite` updates the title before showing.
        self.updateTitle(descriptor.id, descriptor.name, null);
        try self.createComposite(descriptor);
        try self.showComposite(descriptor.id);
        self.active_id = descriptor.id;
        self.last_active_id = descriptor.id;
        self.visible = true;
        self.setCompositeVisible(true);
        self.updatePaneContext();
        _ = self.bar.activate(descriptor.id);
        self.updateComposite();
        if (focus) self.focusActiveComposite();
        try self.on_did_change.fire({});
        try self.on_did_pane_composite_open.fire(.{ .id = descriptor.id, .focus = focus });
        return descriptor;
    }

    /// Port of `CompositePart.hideActiveComposite`: clears the active
    /// composite, empties the title actions and fires the close event.
    pub fn hideActiveComposite(self: *PaneCompositePart) !?[]const u8 {
        const current = self.active_id orelse return null;
        self.setBodyFocused(false);
        if (self.bodies.get(current)) |body| if (body.unmount) |unmount| unmount(body.context);
        if (self.activeContainer()) |node| node.remove();
        self.setCompositeVisible(false);
        self.active_id = null;
        self.updatePaneContext();
        self.last_active_id = current;
        _ = self.bar.deactivate();
        if (self.bodies.getPtr(current)) |body| self.changeViewVisibility(body, false);
        try self.setTitleActions(&.{}, &.{});
        try self.on_did_pane_composite_close.fire(current);
        self.updateComposite();
        return current;
    }

    /// Port of `AbstractPaneCompositePart.hideActivePaneComposite`: hides the
    /// part first, then hides the active composite (which empties the title
    /// label, like `layoutEmptyMessage`).
    pub fn hideActivePaneComposite(self: *PaneCompositePart) !void {
        try self.setVisible(false);
        _ = try self.hideActiveComposite();
        self.title_label = .{};
    }

    pub fn getActivePaneComposite(self: *const PaneCompositePart) ?PaneCompositeDescriptor {
        const id = self.active_id orelse return null;
        return self.getPaneComposite(id);
    }

    /// Restore the persisted CompositePart.activeCompositeSettingsKey without
    /// mounting a hidden viewlet. Use the descriptor-owned ID, not the parsed
    /// storage buffer, so the last-active state remains valid after restore.
    pub fn restoreLastActivePaneCompositeId(self: *PaneCompositePart, id: ?[]const u8) void {
        const value = id orelse return;
        const descriptor = self.getPaneComposite(value) orelse return;
        self.last_active_id = descriptor.id;
    }

    pub fn getLastActivePaneCompositeId(self: *const PaneCompositePart) []const u8 {
        return self.last_active_id orelse "";
    }

    /// Port of `CompositePart.updateTitle`: the title label is shared by all
    /// composites of the part, so an update for a non-active composite is
    /// dropped.
    pub fn updateTitle(self: *PaneCompositePart, id: []const u8, title: []const u8, keybinding: ?[]const u8) void {
        if (self.active_id) |active| {
            if (!std.mem.eql(u8, active, id)) return;
        }
        self.title_label = .{ .title = title, .keybinding = keybinding };
    }

    /// Port of `CompositePart.onTitleAreaUpdate`: the active composite changed
    /// its title or actions.
    pub fn onTitleAreaUpdate(
        self: *PaneCompositePart,
        id: []const u8,
        title: []const u8,
        primary: []const TitleAction,
        secondary: []const TitleAction,
    ) !void {
        if (self.active_id == null or !std.mem.eql(u8, self.active_id.?, id)) return;
        self.updateTitle(id, title, null);
        try self.setTitleActions(primary, secondary);
    }

    /// Port of `CompositePart.collectCompositeActions`.
    pub fn setTitleActions(
        self: *PaneCompositePart,
        primary: []const TitleAction,
        secondary: []const TitleAction,
    ) !void {
        self.primary_actions.clearRetainingCapacity();
        self.secondary_actions.clearRetainingCapacity();
        try self.primary_actions.appendSlice(self.allocator, primary);
        try self.secondary_actions.appendSlice(self.allocator, secondary);
        self.has_actions = self.primary_actions.items.len > 0 or self.secondary_actions.items.len > 0;
    }

    /// Port of `CompositePart.getProgressIndicator`. The terminal view has no
    /// progress indicator inside a composite, so there is nothing to return.
    pub fn getProgressIndicator(self: *const PaneCompositePart, id: []const u8) ?*anyopaque {
        _ = self;
        _ = id;
        return null;
    }

    /// Port of `AbstractPaneCompositePart.snap`: always allow snapping closed,
    /// only allow dragging open when the part contains visible containers.
    pub fn snap(self: *const PaneCompositePart) bool {
        if (self.visible) return true;
        for (self.bar.items.items) |item| {
            if (item.visible) return true;
        }
        return false;
    }

    /// Port of `AbstractPaneCompositePart.updateCompositeBar` state: the part
    /// hosts the composite bar at `position`, or not at all. The DOM container
    /// creation (header/footer/title area) is the owning part's job.
    pub fn setCompositeBar(
        self: *PaneCompositePart,
        show: bool,
        position: CompositeBarPosition,
    ) !bool {
        const wanted: ?CompositeBarPosition = if (show) position else null;
        if (self.composite_bar_position == wanted) return false;
        self.composite_bar_position = wanted;
        try self.on_did_change.fire({});
        return true;
    }

    pub fn shouldShowCompositeBar(self: *const PaneCompositePart) bool {
        return self.composite_bar_position != null;
    }

    pub fn getCompositeBarPosition(self: *const PaneCompositePart) ?CompositeBarPosition {
        return self.composite_bar_position;
    }

    pub fn getPinnedPaneCompositeIds(self: *const PaneCompositePart, allocator: Allocator) ![][]const u8 {
        if (!self.shouldShowCompositeBar()) return allocator.alloc([]const u8, 0);
        const items = try self.bar.pinnedItems(allocator);
        defer allocator.free(items);
        var ids: std.ArrayList([]const u8) = .empty;
        errdefer ids.deinit(allocator);
        for (items) |item| try ids.append(allocator, item.id);
        return ids.toOwnedSlice(allocator);
    }

    pub fn getVisiblePaneCompositeIds(self: *const PaneCompositePart, allocator: Allocator) ![][]const u8 {
        if (!self.shouldShowCompositeBar()) return allocator.alloc([]const u8, 0);
        const items = try self.bar.visibleItems(allocator);
        defer allocator.free(items);
        var ids: std.ArrayList([]const u8) = .empty;
        errdefer ids.deinit(allocator);
        for (items) |item| try ids.append(allocator, item.id);
        return ids.toOwnedSlice(allocator);
    }

    pub fn getPaneCompositeIds(self: *const PaneCompositePart, allocator: Allocator) ![][]const u8 {
        if (!self.shouldShowCompositeBar()) return allocator.alloc([]const u8, 0);
        const items = try allocator.alloc([]const u8, self.bar.items.items.len);
        errdefer allocator.free(items);
        for (self.bar.items.items, 0..) |item, index| items[index] = item.id;
        return items;
    }

    pub fn setVisible(self: *PaneCompositePart, visible: bool) !void {
        if (self.visible == visible) return;
        self.visible = visible;
        self.setCompositeVisible(visible);
        self.updatePaneContext();
        self.updateComposite();
        try self.on_did_change.fire({});
    }

    pub fn isVisible(self: *const PaneCompositePart) bool {
        return self.visible;
    }

    /// First visible composite in bar order.
    pub fn firstVisibleCompositeId(self: *const PaneCompositePart) ?[]const u8 {
        for (self.bar.items.items) |item| {
            if (item.visible and self.getPaneComposite(item.id) != null) return item.id;
        }
        return null;
    }

    /// Ordered, visible descriptors for the bar view. The returned slice is
    /// owned by the caller.
    pub fn visibleComposites(self: *const PaneCompositePart, allocator: Allocator) ![]PaneCompositeDescriptor {
        const ids = try self.getVisibleBarIds(allocator);
        defer allocator.free(ids);
        var result: std.ArrayList(PaneCompositeDescriptor) = .empty;
        errdefer result.deinit(allocator);
        for (ids) |id| {
            const descriptor = self.getPaneComposite(id) orelse continue;
            try result.append(allocator, descriptor);
        }
        return result.toOwnedSlice(allocator);
    }

    /// Visible bar ids regardless of whether the composite bar is hosted by the
    /// part. `visibleComposites` uses this so hiding the bar does not erase the
    /// model; the `get*PaneCompositeIds` API keeps the upstream empty-list
    /// behavior for a hidden bar.
    fn getVisibleBarIds(self: *const PaneCompositePart, allocator: Allocator) ![][]const u8 {
        const items = try self.bar.visibleItems(allocator);
        defer allocator.free(items);
        var ids: std.ArrayList([]const u8) = .empty;
        errdefer ids.deinit(allocator);
        for (items) |item| try ids.append(allocator, item.id);
        return ids.toOwnedSlice(allocator);
    }
};
