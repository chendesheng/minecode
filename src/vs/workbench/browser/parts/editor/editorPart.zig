// Port of the portable group management and grid layout of
// `src/vs/workbench/browser/parts/editor/editorPart.ts`.
//
// The browser part owns the DOM grid widget, the group views and their sash
// controls. This port keeps the group registry, the oriented split tree from
// `src/vs/base/browser/ui/grid/grid.zig`, branch demotion when a group
// collapses, and the sash hit-test/resize math. The terminal part receives
// editor focus transitions. Each focused control supplies its own caret,
// projected and clipped by the UI box tree.
//
// `GroupView` is a comptime parameter with this contract:
//
//   group: *EditorGroup
//   rect: ui.Rect
//   init(allocator, group) GroupView
//   deinit() void
//   layout() void
//   on_did_focus: Emitter(*GroupView)
//
// The part owns the group views and destroys them in `deinit`; the TUI group
// view destroys its tab views there as well.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const Emitter = @import("../../../../base/common/event.zig").Emitter;
const layout_service = @import("../../../services/layout/browser/layoutService.zig");
const theme_colors_mod = @import("../../themeColors.zig");
const editor_options = @import("editor.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Part = @import("../../part.zig").Part;
const editor_panes = @import("editorPanes.zig");
const grid = @import("../../../../base/browser/ui/grid/grid.zig");
const split_view = @import("../../../../base/browser/ui/splitview/splitview.zig");
const sash_mod = @import("../../../../base/browser/ui/sash/sash.zig");
const centered_view_layout = @import("../../../../base/browser/ui/centered/centeredViewLayout.zig");
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");
const editor_mod = @import("../../../common/editor.zig");

const GroupDirection = editor_groups.GroupDirection;
const Orientation = grid.Orientation;

/// Upstream's terminal-adapted minimum pane sizes. The browser uses pixel
/// minima on its grid views; cells are the terminal unit.
pub const min_pane_width = layout_service.widthInCells(editor_panes.default_min_dimensions.width);
pub const min_pane_height: usize = 3;

pub fn EditorPart(comptime GroupView: type) type {
    return struct {
        const Self = @This();
        const LayoutNode = grid.Node(*GroupView);
        const SerializableGrid = grid.SerializableGrid(*GroupView, editor_mod.GroupIdentifier);

        base: Part,
        file_editor_factory: ?editor_mod.IFileEditorFactory = null,
        when_restored: @import("../../../../base/common/async.zig").Barrier = .{},
        watermark_enabled: bool = true,
        watermark_colors: @import("editorGroupWatermark.zig").Colors = @import("editorGroupWatermark.zig").Colors.fromTheme(null),
        watermark_shortcuts: ?@import("editorGroupView.zig").WatermarkShortcuts = null,
        maximized_group: ?*GroupView = null,
        on_did_change_group_maximized: Emitter(bool),
        on_did_focus: Emitter(void),
        on_did_add_group: Emitter(*GroupView),
        on_did_remove_group: Emitter(*GroupView),
        on_did_move_group: Emitter(*GroupView),
        on_did_close_editor: Emitter(@import("../../../services/editor/common/editorService.zig").IEditorCloseEvent),
        visible: bool = true,
        part_options: editor_options.EditorPartOptions = .{},
        on_did_change_editor_part_options: Emitter(editor_options.EditorPartOptionsChange),
        part_configuration: ?configuration.IConfigurationService = null,
        part_configuration_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
        enforced_part_options: std.ArrayList(*EnforcedPartOptions) = .empty,
        allocator: Allocator,
        service: *editor_groups.EditorGroupsService,
        group_views: std.ArrayList(*GroupView),
        root: *LayoutNode,
        grid_element: ?*ui.Node = null,
        modal: @import("modalEditorPart.zig").ModalEditorPart(GroupView) = .{},
        /// Cell-border terminals draw dividers on cell edges. The glyph
        /// fallback needs a gutter cell.
        cell_borders: bool = false,
        /// The split whose boundary is being dragged, if any.
        active_sash: ?*LayoutNode = null,
        sashes: @import("../../../../base/browser/ui/sash/sash.zig").SashContainer(*LayoutNode) = .{},
        /// Upstream grid widget `boundarySashes`, forwarded to group views.
        boundary_sashes: ?sash_mod.IBoundarySashes = null,
        /// Last viewport assigned by `layout`; sash resizes reuse it.
        viewport: ui.Rect = .{},
        /// Full editor area supplied by Layout; the centered view derives
        /// `viewport` from this rectangle.
        outer_viewport: ui.Rect = .{},
        centered_view: centered_view_layout.CenteredViewLayout,
        color_changes: ?*@import("../../themeColors.zig").ColorChanges = null,
        window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
        editor_focused: bool = true,
        focus_key: ?@import("../../../../platform/contextkey/common/contextkey.zig").IContextKey = null,
        tab_navigation: ?@import("editorGroupView.zig").TabNavigation = null,
        pane_registry: ?*@import("editorPaneRegistry.zig").Registry = null,
        title_host: ?@import("editorTitleControl.zig").Host = null,
        group_host: ?GroupRenderHost = null,
        rendering: bool = false,
        render_again: bool = false,

        pub const PresentationInfo = struct {
            centered: bool,
            collapsed_sash: ?ui.Rect,
        };

        pub const GroupRenderHost = struct {
            context: *anyopaque,
            render_pane: *const fn (*anyopaque, *GroupView, bool) anyerror!void,
            presentation_info: *const fn (*anyopaque) ?PresentationInfo,
            palette: *const fn (*anyopaque) ?*const theme_colors_mod.ThemeColors,
            release: *const fn (*anyopaque) void,
        };

        pub fn bindContextKeys(self: *Self, keys: @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService) !void {
            self.focus_key = try keys.createKey("editorFocus", .{ .boolean = false });
            self.modal.modal_key = try keys.createKey("editorPartModal", .{ .boolean = false });
        }

        pub fn attachPresentation(self: *Self, win: *ui.Window, services: anytype) !void {
            const Binding = struct {
                part: *Self,
                services: @TypeOf(services),
                allocator: Allocator,

                fn renderPane(context: *anyopaque, pane: *GroupView, active: bool) anyerror!void {
                    const binding: *@This() = @ptrCast(@alignCast(context));
                    const window = binding.part.base.ui_window orelse return;
                    try pane.render(window.document(), &binding.services.group, active, binding.part.cell_borders);
                }
                fn presentationInfo(context: *anyopaque) ?PresentationInfo {
                    const binding: *@This() = @ptrCast(@alignCast(context));
                    const manager = binding.services.layout_service;
                    const geometry = manager.terminal_geometry orelse return null;
                    const collapsed_sash = if (manager.isSashHighlighted(.sidebar) and !geometry.sidebarShown()) blk: {
                        const rects = geometry.workbenchGridLayout();
                        break :blk ui.Rect.fromFloats(@floatFromInt(rects.sidebarSashCell()), rects.sidebar.floatY(), 1, rects.sidebar.floatH());
                    } else null;
                    return .{
                        .centered = binding.part.isLayoutCentered(),
                        .collapsed_sash = collapsed_sash,
                    };
                }
                fn palette(context: *anyopaque) ?*const theme_colors_mod.ThemeColors {
                    const binding: *@This() = @ptrCast(@alignCast(context));
                    return binding.services.group.tabs_options.palette.*;
                }
                fn release(context: *anyopaque) void {
                    const binding: *@This() = @ptrCast(@alignCast(context));
                    binding.allocator.destroy(binding);
                }
            };
            const binding = try self.allocator.create(Binding);
            errdefer self.allocator.destroy(binding);
            binding.* = .{ .part = self, .services = services, .allocator = self.allocator };
            if (self.group_host) |old| old.release(old.context);
            self.group_host = .{
                .context = binding,
                .render_pane = Binding.renderPane,
                .presentation_info = Binding.presentationInfo,
                .palette = Binding.palette,
                .release = Binding.release,
            };
            self.base.ui_window = win;
            self.watermark_shortcuts = services.shortcuts;
            self.title_host = .{
                .menus = services.menu_service,
                .context_keys = services.context_keys,
                .window = win,
                .request_update = requestUpdateErased,
                .update_context = self,
            };
            self.modal.registry = services.commands;
            self.tab_navigation = .{
                .layout = services.layout_service.interface(),
                .editors = services.code_editor_service,
                .mode = services.tab_focus,
            };
            for (self.group_views.items) |view| view.tab_navigation = &self.tab_navigation.?;
        }

        fn requestUpdateErased(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.requestUpdate();
        }

        pub fn requestUpdate(self: *Self) void {
            if (self.base.ui_window) |window| window.requestPresentation();
        }

        /// Host presentation step: synchronize the editor groups and their
        /// retained views before the window paints the frame.
        pub fn renderForPresentation(self: *Self) void {
            self.updateDom();
        }

        fn layoutContents(base: *Part) void {
            const self: *Self = @alignCast(@fieldParentPtr("base", base));
            if (self.visible) if (self.base.bounds) |bounds| self.layout(bounds);
            self.requestUpdate();
        }

        fn renderOnce(self: *Self) !void {
            const host = self.group_host orelse return;
            const win = self.base.ui_window orelse return;
            const presentation = host.presentation_info(host.context) orelse return;
            if (self.grid_element == null or self.base.bounds == null) return;
            try self.prepareEditorArea();
            const palette = host.palette(host.context);
            const active = self.service.activeGroup();
            if (self.visible) {
                if (self.maximized_group) |expanded| {
                    try host.render_pane(host.context, expanded, expanded.group == active);
                } else {
                    for (self.group_views.items) |pane| {
                        if (pane == self.modal.view) continue;
                        try host.render_pane(host.context, pane, pane.group == active);
                    }
                }
            }

            const sash_css = @import("../../../../base/browser/ui/sash/sash_css.zig");
            try self.renderDecorations(
                self.visible,
                presentation.centered,
                palette,
                sash_css.hoverStyle(if (palette) |colors| colors.sashHoverBorder() else null).background.?,
                presentation.collapsed_sash,
            );
            if (comptime @hasDecl(GroupView, "activeTab")) {
                if (self.modal.view) |view| {
                    try self.modal.render(win, palette);
                    try host.render_pane(host.context, view, view.group == active);
                }
            }
        }

        fn updateDom(self: *Self) void {
            if (self.group_host == null) return;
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

        /// Creates the part and the group view for the service's first group.
        pub fn init(
            allocator: Allocator,
            service: *editor_groups.EditorGroupsService,
        ) !*Self {
            return initWithState(allocator, service, null);
        }

        pub fn initWithState(allocator: Allocator, service: *editor_groups.EditorGroupsService, saved: ?editor_groups.SerializedGrid) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            self.* = .{
                .on_did_change_editor_part_options = .init(allocator),
                .on_did_change_group_maximized = .init(allocator),
                .on_did_focus = .init(allocator),
                .on_did_add_group = .init(allocator),
                .on_did_remove_group = .init(allocator),
                .on_did_move_group = .init(allocator),
                .on_did_close_editor = .init(allocator),
                .base = Part.init(allocator, .editor, Self),
                .allocator = allocator,
                .service = service,
                .group_views = .empty,
                .root = undefined,
                .centered_view = undefined,
            };
            self.centered_view = centered_view_layout.CenteredViewLayout.init(allocator, .{
                .context = self,
                .get_minimum_width = centeredViewMinimumWidth,
                .get_maximum_width = centeredViewMaximumWidth,
                .layout = layoutCenteredView,
            }, null);
            errdefer self.centered_view.deinit();
            self.base.create_content_area = createContentArea;
            self.base.layout_contents = layoutContents;
            errdefer self.base.deinit();
            errdefer self.on_did_change_editor_part_options.deinit();
            errdefer self.group_views.deinit(self.allocator);

            errdefer for (self.group_views.items) |view| {
                view.deinit();
                allocator.destroy(view);
            };
            for (service.groups.items) |group| _ = try self.createView(group);
            if (saved) |state| {
                var restore = GridDeserializer{ .part = self };
                defer restore.seen.deinit(allocator);
                self.root = try SerializableGrid.deserialize(allocator, state, &restore, GridDeserializer.fromJSON);
                errdefer grid.deinitRoot(*GroupView, allocator, self.root);
                if (restore.seen.count() != self.count()) return error.InvalidGrid;
            } else {
                self.root = try grid.initNode(*GroupView, allocator, self.group_views.items[0]);
                errdefer grid.deinitRoot(*GroupView, allocator, self.root);
                // Before serializedGrid, sessions stored only a group list.
                for (self.group_views.items[1..], 0..) |view, index| {
                    try grid.splitRoot(*GroupView, allocator, &self.root, self.group_views.items[index], .horizontal, view, false);
                }
            }
            self.syncGroupVisibility();
            self.notifyGroupIndexChange();
            return self;
        }

        fn createContentArea(base: *Part, parent: *ui.Node) !*ui.Node {
            const self: *Self = @alignCast(@fieldParentPtr("base", base));
            const css = @import("../../workbenchCss.zig");
            const container = try parent.ownerDocument().createElement(.div);
            try container.addClass(css.editor_group.Class.grid_view_container);
            _ = try parent.appendChild(container);
            const grid_element = try parent.ownerDocument().createElement(.div);
            try grid_element.addClass(css.gridview.Class.monaco_grid_view);
            _ = try container.appendChild(grid_element);
            self.grid_element = grid_element;
            self.centered_view.attachSashes(grid_element);
            if (@hasDecl(GroupView, "createContainer")) for (self.group_views.items) |view| try self.mountGroup(view, grid_element);
            if (@hasDecl(GroupView, "setEmptyGroupFocus"))
                try self.when_restored.wait(self.allocator, .{ .context = self, .run = restoreGroupFocus });
            return container;
        }

        // The terminal has no browser focus transfer on showing a window.
        // Once editors settle, give an empty active group its initial focus
        // only if no other part or control has taken it during startup.
        fn restoreGroupFocus(context: *anyopaque) !void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (!self.visible or !self.editor_focused or self.base.ui_window == null) return;
            if (self.activeView()) |view| view.setEmptyGroupFocus(true);
        }

        pub fn setVisible(self: *Self, visible: bool) !void {
            if (self.visible == visible) return;
            self.visible = visible;
            if (!visible) self.cancelSashDrag();
            try self.base.setVisible(visible);
            self.syncGroupVisibility();
        }

        fn groupViewVisible(self: *const Self, view: *GroupView) bool {
            if (self.modal.view == view) return self.visible;
            return self.visible and (self.maximized_group == null or self.maximized_group == view);
        }

        fn syncGroupVisibility(self: *Self) void {
            if (!@hasDecl(GroupView, "setVisible")) return;
            for (self.group_views.items) |view| view.setVisible(self.groupViewVisible(view));
        }

        /// Port of `EditorPart.centerLayout`: the centered widget owns the
        /// split state and activates or removes it atomically.
        pub fn centerLayout(self: *Self, active: bool) !void {
            try self.centered_view.activate(active);
        }

        /// Port of `EditorPart.isLayoutCentered`.
        pub fn isLayoutCentered(self: *const Self) bool {
            return self.centered_view.isActive();
        }

        /// Upstream persists this state in `profileMemento`; the workbench
        /// profile storage stores the same value when it differs from default.
        pub fn centeredViewState(self: *const Self) ?centered_view_layout.CenteredViewState {
            if (self.centered_view.isDefault(self.centered_view.state)) return null;
            return self.centered_view.state;
        }

        pub fn restoreCenteredViewState(self: *Self, state: ?centered_view_layout.CenteredViewState) void {
            self.centered_view.state = state orelse centered_view_layout.default_state;
        }

        /// Upstream `EditorPart.setBoundarySashes`: the grid widget hands the
        /// boundary sashes to every group view.
        pub fn setBoundarySashes(self: *Self, sashes: sash_mod.IBoundarySashes) void {
            self.boundary_sashes = sashes;
            self.centered_view.boundary_sashes = sashes;
            if (!@hasDecl(GroupView, "setBoundarySashes")) return;
            for (self.group_views.items) |view| view.setBoundarySashes(sashes);
        }

        pub fn restoreEditors(self: *Self, panes: anytype) !void {
            for (self.group_views.items) |group| try group.restoreEditors(panes);
            try self.when_restored.open(self.allocator);
        }

        /// The terminal destroys group models before tab inputs (their
        /// listeners refer to those inputs). Detach group-view listeners
        /// before the groups service releases the models.
        pub fn disposeGroupModelListeners(self: *Self) void {
            self.modal.disposeListeners();
            if (@hasDecl(GroupView, "disposeModelListeners")) {
                for (self.group_views.items) |view| view.disposeModelListeners();
            }
        }

        pub fn deinit(self: *Self) void {
            if (self.group_host) |host| {
                host.release(host.context);
                self.group_host = null;
            }
            self.centered_view.deinit();
            self.sashes.deinit(self.allocator);
            self.when_restored.deinit(self.allocator);
            if (self.part_configuration_listener) |listener| listener.dispose();
            for (self.enforced_part_options.items) |entry| self.allocator.destroy(entry);
            self.enforced_part_options.deinit(self.allocator);
            self.on_did_change_group_maximized.deinit();
            self.on_did_focus.deinit();
            self.on_did_add_group.deinit();
            self.on_did_remove_group.deinit();
            self.on_did_move_group.deinit();
            self.on_did_close_editor.deinit();
            self.base.deinit();
            for (self.group_views.items) |view| {
                view.deinit();
                self.allocator.destroy(view);
            }
            self.on_did_change_editor_part_options.deinit();
            self.modal.detach();
            self.group_views.deinit(self.allocator);
            grid.deinitRoot(*GroupView, self.allocator, self.root);
            self.allocator.destroy(self);
        }

        pub fn bindPartOptions(self: *Self, binding: configuration.IConfigurationService) !void {
            const sub = if (binding.on_did_change_configuration) |changes| try changes.listenDisposable(self, onConfigurationUpdated) else null;
            if (self.part_configuration_listener) |listener| listener.dispose();
            self.part_configuration_listener = sub;
            self.part_configuration = binding;
            self.handleChangedPartOptions();
        }

        fn onConfigurationUpdated(change: configuration.Change, self: *Self) !void {
            // The cell title also reserves a breadcrumb row and the empty
            // group owns a watermark. A binding replacement resets all keys.
            if (change.keys.len == 0 or editor_options.impactsEditorPartOptions(change) or
                configuration.affectsConfiguration(change, "breadcrumbs.enabled") or
                configuration.affectsConfiguration(change, @import("editorGroupWatermark.zig").settings_key))
                self.handleChangedPartOptions();
        }

        const EnforcedPartOptions = struct {
            part: *Self,
            show_tabs: layout_service.EditorTabsMode,

            fn dispose(entry: *@This()) void {
                const part = entry.part;
                for (part.enforced_part_options.items, 0..) |item, index| {
                    if (item != entry) continue;
                    _ = part.enforced_part_options.orderedRemove(index);
                    part.allocator.destroy(entry);
                    part.handleChangedPartOptions();
                    return;
                }
            }
        };

        /// showTabs is the only enforced option on the terminal today.
        pub fn enforcePartOptions(self: *Self, mode: layout_service.EditorTabsMode) !Disposable {
            const entry = try self.allocator.create(EnforcedPartOptions);
            errdefer self.allocator.destroy(entry);
            entry.* = .{ .part = self, .show_tabs = mode };
            try self.enforced_part_options.append(self.allocator, entry);
            self.handleChangedPartOptions();
            return Disposable.from(EnforcedPartOptions, entry, EnforcedPartOptions.dispose);
        }

        pub fn onFileIconThemeChanged(self: *Self) !void {
            self.handleChangedPartOptions();
        }

        pub fn handleChangedPartOptions(self: *Self) void {
            const old = self.part_options;
            const config = self.part_configuration;
            const enforced = self.enforced_part_options.getLastOrNull();
            self.watermark_enabled = if (config) |service| service.getBool(@import("editorGroupWatermark.zig").settings_key, true) else true;
            self.part_options.label_format = getLabelFormat(config);
            self.part_options.show_tabs = getTabsMode(config, if (enforced) |entry| entry.show_tabs else null);
            self.part_options.breadcrumbs_enabled = @import("breadcrumbs.zig").Settings.load(config).enabled;
            self.on_did_change_editor_part_options.fire(.{ .old = old, .new = self.part_options }) catch {};
        }

        fn getLabelFormat(config: ?configuration.IConfigurationService) editor_options.LabelFormat {
            const service = config orelse return .default;
            const setting = service.getValue("workbench.editor.labelFormat") orelse return .default;
            if (setting.* != .string) return .default;
            return std.meta.stringToEnum(editor_options.LabelFormat, setting.string) orelse .default;
        }

        fn getTabsMode(config: ?configuration.IConfigurationService, enforced: ?layout_service.EditorTabsMode) layout_service.EditorTabsMode {
            if (enforced) |mode| return mode;
            const service = config orelse return .multiple;
            const setting = service.getValue(layout_service.LayoutSettings.editor_tabs_mode) orelse return .multiple;
            return layout_service.editorTabsMode(setting.*, .multiple);
        }

        pub fn count(self: *const Self) usize {
            return self.group_views.items.len;
        }

        pub fn minimumWidth(self: *const Self, height: usize) usize {
            if (self.centered_view.isActive()) return self.centered_view.minimumWidth();
            return self.gridMinimumWidth(height);
        }

        fn gridMinimumWidth(self: *const Self, height: usize) usize {
            const width = self.root.minimumWidth(min_pane_width, @intFromBool(!self.cell_borders));
            // The glyph frame surrounds the grid only above its compact cutoff.
            return if (!self.cell_borders and width >= 24 and height >= 14) width + 2 else width;
        }

        /// Quick Input can cover a stationary pointer without a mouseleave.
        /// Editor blur alone is insufficient since Accessible View borrows
        /// the focused hover and listens for subsequent content changes.
        pub fn onQuickInputShow(self: *Self) !void {
            const group = self.activeView() orelse return;
            const tab = group.activeTab() orelse return;
            tab.hideEditorHovers();
        }

        /// Terminal adapter for EditorPart's DOM focus tracker. Invoke only
        /// for part focus, active-editor, or overlay focus events.
        pub fn setEditorFocus(self: *Self, owns_focus: bool, blocked: bool) void {
            // Quick input retains the invoking part's command context while
            // its own field takes text focus.
            const focused = owns_focus and !blocked;
            self.editor_focused = focused;
            const active = self.activeView();
            for (self.group_views.items) |pane| {
                const group_focused = focused and active == pane;
                if (@hasDecl(GroupView, "setEmptyGroupFocus")) pane.setEmptyGroupFocus(group_focused);
                if (!group_focused) {
                    if (pane.watermark) |*watermark| watermark.blur();
                }
                for (pane.tabs.items) |tab| {
                    const active_tab = group_focused and pane.activeTab() == tab;
                    if (@hasDecl(@typeInfo(@TypeOf(tab)).pointer.child, "setEditorFocused")) tab.setEditorFocused(active_tab) else _ = tab.view.setFocused(active_tab);
                }
            }
            if (self.focus_key) |key| key.set(.{ .boolean = owns_focus });
            self.modal.setFocused(owns_focus);
        }

        const navigation = @import("../../../services/editor/common/editorService.zig");

        pub fn navigationHost(self: *Self) navigation.IEditorNavigationHost {
            return .{
                .context = self,
                .active_changed = &self.service.on_did_active_editor_change,
                .visible_changed = &self.service.on_did_visible_editors_change,
                .closed = &self.on_did_close_editor,
                .active_group = navigationActiveGroup,
                .active_pane = navigationActivePane,
                .activate_group = navigationActivateGroup,
                .reveal_active = navigationRevealActive,
                .restore_closed = navigationRestoreClosed,
                .visit_paths = visitNavigationPaths,
            };
        }

        fn navigationPart(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn navigationActiveGroup(context: *anyopaque) editor_mod.GroupIdentifier {
            return navigationPart(context).service.activeGroup().id;
        }

        fn navigationActivePane(context: *anyopaque, source: navigation.IEditorNavigationHost.PaneSource) ?navigation.NavigationPane {
            const pane = navigationPart(context).activeView() orelse return null;
            const tab = (switch (source) {
                .model => pane.activeTab(),
                .mounted => pane.panes.activePane(),
            }) orelse return null;
            if (source == .mounted and tab.terminal_control != null) return null;
            return tab.navigationPane();
        }

        fn navigationActivateGroup(context: *anyopaque, id: editor_mod.GroupIdentifier) bool {
            const self = navigationPart(context);
            const group = self.service.getGroup(id) orelse return false;
            if (self.viewForGroup(group) == null) return false;
            self.service.activateGroup(group);
            return true;
        }

        fn navigationRevealActive(context: *anyopaque) void {
            const pane = navigationPart(context).activeView() orelse return;
            const tab = pane.activeTab() orelse return;
            pane.activateTab(tab) catch {};
            tab.focusEditor();
        }

        fn navigationRestoreClosed(context: *anyopaque, index: usize, pinned: bool) void {
            const pane = navigationPart(context).activeView() orelse return;
            const tab = pane.activeTab() orelse return;
            if (index < pane.tabs.items.len) _ = pane.group.model.moveEditor(tab.input, @intCast(index)) catch {};
            if (pinned) _ = pane.group.model.pin(tab.input) catch {};
        }

        fn visitNavigationPaths(context: *anyopaque, visitor: *anyopaque, visit: *const fn (*anyopaque, []const u8) void) void {
            for (navigationPart(context).group_views.items) |pane| {
                for (pane.tabs.items) |tab| {
                    if (tab.terminal_control == null) visit(visitor, tab.editor.path);
                }
            }
        }

        /// The modal group shares the service and pane registry, but has its
        /// own container outside the main part's serializable split tree.
        pub fn createModalEditorPart(self: *Self) !*GroupView {
            if (self.modal.view) |view| return view;
            const group = try self.service.createModalGroup();
            errdefer self.service.removeGroup(group) catch {};
            errdefer self.modal.detach();
            const view = try self.createView(group);
            self.modal.layout();
            self.requestUpdate();
            self.on_did_add_group.fire(view) catch {};
            return view;
        }

        pub fn activeView(self: *const Self) ?*GroupView {
            return self.viewForGroup(self.service.activeGroup());
        }

        pub fn interface(self: *Self) editor_groups.IEditorGroupsService {
            return .{ .context = self, .active_group = activeGroup, .get_group = getGroupContext, .get_groups_in_grid_order = getGroupsInGridOrder, .find_group = findGroupView, .arrange_groups = arrangeGroupsContext, .add_group = addGroupContext, .activate_group = activateGroupContext, .move_group = moveGroupContext };
        }

        fn getGroupContext(context: *anyopaque, id: editor_mod.GroupIdentifier) ?editor_groups.IEditorGroup {
            const self: *Self = @ptrCast(@alignCast(context));
            const group = self.service.getGroup(id) orelse return null;
            return (self.viewForGroup(group) orelse return null).interface();
        }

        fn getGroupsInGridOrder(context: *anyopaque, allocator: Allocator) ![]editor_groups.IEditorGroup {
            const self: *Self = @ptrCast(@alignCast(context));
            const views = try self.orderedViews(allocator);
            defer allocator.free(views);
            const groups = try allocator.alloc(editor_groups.IEditorGroup, views.len);
            for (views, groups) |view, *group| group.* = view.interface();
            return groups;
        }

        fn addGroupContext(context: *anyopaque, source: editor_mod.GroupIdentifier, direction: GroupDirection) !editor_groups.IEditorGroup {
            const self: *Self = @ptrCast(@alignCast(context));
            const group = self.service.getGroup(source) orelse return error.ViewNotFound;
            const view = self.viewForGroup(group) orelse return error.ViewNotFound;
            return (try self.addGroup(view, direction)).interface();
        }

        fn activateGroupContext(context: *anyopaque, id: editor_mod.GroupIdentifier) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const group = self.service.getGroup(id) orelse return;
            self.service.activateGroup(group);
        }

        fn moveGroupContext(context: *anyopaque, source: editor_mod.GroupIdentifier, target: editor_mod.GroupIdentifier, direction: GroupDirection) !editor_groups.IEditorGroup {
            const self: *Self = @ptrCast(@alignCast(context));
            const source_group = self.service.getGroup(source) orelse return error.ViewNotFound;
            const target_group = self.service.getGroup(target) orelse return error.ViewNotFound;
            const source_view = self.viewForGroup(source_group) orelse return error.ViewNotFound;
            const target_view = self.viewForGroup(target_group) orelse return error.ViewNotFound;
            self.setMaximizedGroup(null);
            self.cancelSashDrag();
            try self.moveGroupView(source_view, target_view, orientationForDirection(direction), direction == .LEFT or direction == .UP);
            return source_view.interface();
        }

        fn orientationForDirection(direction: GroupDirection) Orientation {
            return switch (direction) {
                .LEFT, .RIGHT => .horizontal,
                .UP, .DOWN => .vertical,
            };
        }

        /// Upstream addGroup: create the adjacent group in the shared grid.
        pub fn addGroup(self: *Self, source: *GroupView, direction: GroupDirection) !*GroupView {
            self.setMaximizedGroup(null);
            self.cancelSashDrag();
            return self.splitGroup(source, orientationForDirection(direction), direction == .LEFT or direction == .UP);
        }

        pub fn addGroupInactive(self: *Self, source: *GroupView, direction: GroupDirection) !*GroupView {
            self.setMaximizedGroup(null);
            self.cancelSashDrag();
            return self.splitGroupActivation(source, orientationForDirection(direction), direction == .LEFT or direction == .UP, false);
        }

        fn arrangeGroupsContext(context: *anyopaque, arrangement: editor_groups.GroupsArrangement) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.arrangeGroups(arrangement);
        }

        pub fn arrangeGroups(self: *Self, arrangement: editor_groups.GroupsArrangement) void {
            switch (arrangement) {
                .EVEN => {
                    if (self.count() < 2) return;
                    self.root.distributeViewSizes();
                    self.layoutGrid();
                },
                .MAXIMIZE => self.maximizeGroup(self.activeView() orelse return),
            }
        }

        fn activeGroup(context: *anyopaque) ?editor_groups.IEditorGroup {
            const self: *Self = @ptrCast(@alignCast(context));
            const view = self.activeView() orelse return null;
            return view.interface();
        }

        fn findGroupView(context: *anyopaque, scope: editor_groups.IFindGroupScope, source: editor_mod.GroupIdentifier, wrap: bool) !?editor_groups.IEditorGroup {
            const self: *Self = @ptrCast(@alignCast(context));
            const group = self.service.getGroup(source) orelse return error.ViewNotFound;
            const source_view = self.viewForGroup(group) orelse return error.ViewNotFound;
            const target = try self.findGroup(scope, source_view, wrap) orelse return null;
            return target.interface();
        }

        pub fn findGroup(self: *Self, scope: editor_groups.IFindGroupScope, source: *GroupView, wrap: bool) !?*GroupView {
            return switch (scope) {
                .direction => |direction| self.doFindGroupByDirection(direction, source, wrap),
                .location => |location| self.doFindGroupByLocation(location, source, wrap),
            };
        }

        fn doFindGroupByLocation(self: *Self, location: editor_groups.GroupLocation, source: *GroupView, wrap: bool) !?*GroupView {
            const groups = try self.orderedViews(self.allocator);
            defer self.allocator.free(groups);
            const index = std.mem.indexOfScalar(*GroupView, groups, source) orelse return error.ViewNotFound;
            return switch (location) {
                .first => groups[0],
                .last => groups[groups.len - 1],
                .next => if (index + 1 < groups.len) groups[index + 1] else if (wrap) groups[0] else null,
                .previous => if (index > 0) groups[index - 1] else if (wrap) groups[groups.len - 1] else null,
            };
        }

        fn doFindGroupByDirection(self: *Self, direction: GroupDirection, source: *GroupView, wrap: bool) !?*GroupView {
            const neighbours = try grid.getNeighborViews(*GroupView, self.allocator, self.root, source, switch (direction) {
                .UP => .up,
                .RIGHT => .right,
                .DOWN => .down,
                .LEFT => .left,
            }, wrap);
            defer self.allocator.free(neighbours);
            // Stable grid order breaks ties, as in the upstream stable MRU sort.
            var first: ?*GroupView = null;
            var best: isize = std.math.maxInt(isize);
            const recent = self.service.most_recent_active_groups.items;
            for (neighbours) |view| {
                const rank: isize = if (std.mem.indexOfScalar(*editor_groups.EditorGroup, recent, view.group)) |index| @intCast(index) else -1;
                if (rank < best) {
                    first = view;
                    best = rank;
                }
            }
            return first;
        }

        pub fn viewForGroup(self: *const Self, group: *editor_groups.EditorGroup) ?*GroupView {
            for (self.group_views.items) |view| {
                if (view.group == group) return view;
            }
            return null;
        }

        const GridDeserializer = struct {
            part: *Self,
            seen: std.AutoHashMapUnmanaged(editor_mod.GroupIdentifier, void) = .empty,

            fn fromJSON(context: *@This(), id: editor_mod.GroupIdentifier, maximized: bool) !*GroupView {
                const group = context.part.service.getGroup(id) orelse return error.InvalidGrid;
                const entry = try context.seen.getOrPut(context.part.allocator, id);
                if (entry.found_existing) return error.InvalidGrid;
                const view = context.part.viewForGroup(group) orelse return error.InvalidGrid;
                if (maximized) context.part.maximized_group = view;
                return view;
            }
        };

        fn groupToJSON(_: void, view: *GroupView) !editor_mod.GroupIdentifier {
            return view.group.id;
        }

        pub fn createState(self: *Self, allocator: Allocator, registry: *@import("../../../common/editor/editorFactory.zig").EditorFactoryRegistry) !editor_groups.SerializedEditorPart {
            var state = try self.service.serializePart(allocator, registry);
            errdefer state.deinit(allocator);
            state.serialized_grid = try SerializableGrid.serialize(allocator, self.root, self.maximized_group, {}, groupToJSON);
            if (@hasField(GroupView, "tabs")) {
                const Tab = @typeInfo(@TypeOf(self.group_views.items[0].tabs.items[0])).pointer.child;
                if (@hasDecl(Tab, "saveEditorViewState")) {
                    var memento = @import("editorPane.zig").EditorMemento{ .allocator = allocator };
                    defer memento.deinit();
                    // Active group last for shared-view-state fallback.
                    for ([_]bool{ false, true }) |active| for (self.group_views.items) |group| {
                        if (self.modal.view == group or (group.group == self.service.mainGroup()) != active) continue;
                        for (group.tabs.items) |tab| {
                            const serializer = registry.getEditorSerializer(tab.editorInput()) orelse continue;
                            if (!serializer.canSerialize(serializer.context, tab.editorInput())) continue;
                            if (try tab.saveEditorViewState(allocator, group.group.id)) |entry| {
                                errdefer entry.deinit(allocator);
                                try memento.saveEditorState(entry);
                            }
                        }
                    };
                    state.editor_view_states = try memento.entries.toOwnedSlice(allocator);
                }
            }
            return state;
        }

        /// Upstream `addGroup(location, direction)`: creates the group view and
        /// inserts it into the split tree beside `target`.
        pub fn splitGroup(
            self: *Self,
            target: *GroupView,
            direction: Orientation,
            new_first: bool,
        ) !*GroupView {
            return self.splitGroupActivation(target, direction, new_first, true);
        }

        fn splitGroupActivation(
            self: *Self,
            target: *GroupView,
            direction: Orientation,
            new_first: bool,
            activate: bool,
        ) !*GroupView {
            if (self.modal.view == target) return error.SplitUnsupported;
            const group_direction: GroupDirection = switch (direction) {
                .horizontal => if (new_first) .LEFT else .RIGHT,
                .vertical => if (new_first) .UP else .DOWN,
            };
            const group = if (activate)
                try self.service.addGroup(target.group, group_direction)
            else
                try self.service.addGroupInactive(target.group, group_direction);
            errdefer _ = self.service.removeGroup(group) catch {};

            const view = try self.createView(group);
            errdefer {
                _ = self.group_views.pop();
                view.deinit();
                self.allocator.destroy(view);
            }

            try grid.splitRoot(
                *GroupView,
                self.allocator,
                &self.root,
                target,
                direction,
                view,
                new_first,
            );
            // Grid.addView assigns the new bounds before onDidAddGroup.
            self.layoutGrid();
            self.on_did_add_group.fire(view) catch {};
            self.notifyGroupIndexChange();
            return view;
        }

        pub fn maximizeGroup(self: *Self, view: *GroupView) void {
            if (self.maximized_group == view) return;
            self.service.activateGroup(view.group);
            view.syncActivePane();
            self.setMaximizedGroup(view);
        }

        pub fn restoreGroupSizes(self: *Self) void {
            if (self.maximized_group == null) return;
            self.setMaximizedGroup(null);
        }

        pub fn toggleExpandGroup(self: *Self, view: *GroupView) void {
            if (self.maximized_group == view) self.restoreGroupSizes() else self.maximizeGroup(view);
        }

        pub fn setMaximizedGroup(self: *Self, view: ?*GroupView) void {
            if (self.maximized_group == view) return;
            const was_maximized = self.maximized_group != null;
            self.maximized_group = view;
            self.layoutGrid();
            if (was_maximized != (view != null)) self.on_did_change_group_maximized.fire(view != null) catch {};
        }

        pub fn hasMoreThanOneColumn(self: *const Self) bool {
            return hasColumns(self.root);
        }

        fn hasColumns(node: *const LayoutNode) bool {
            return switch (node.kind) {
                .leaf => false,
                .split => |split| split.direction == .horizontal or hasColumns(split.first) or hasColumns(split.second),
            };
        }

        /// Upstream `removeGroup`: removes the view from the grid and the
        /// service, then disposes the view. The last group is kept.
        pub fn removeView(self: *Self, view: *GroupView) bool {
            if (self.group_views.items.len <= 1) return false;
            self.cancelSashDrag();
            // Keep the group's DOM alive through view.deinit after detaching.
            const block = if (self.modal.view == view) self.modal.backdrop else null;
            if (block) |node| _ = node.retain();
            defer if (block) |node| node.release();
            if (self.modal.view == view) {
                self.modal.detach();
            } else if (!grid.removeRoot(*GroupView, self.allocator, &self.root, view)) return false;

            for (self.group_views.items, 0..) |candidate, index| {
                if (candidate == view) {
                    _ = self.group_views.orderedRemove(index);
                    break;
                }
            }
            // `removeGroup` unlistens the model from the group's inputs; run it
            // before the view (and its tabs) are disposed.
            if (self.maximized_group == view) self.setMaximizedGroup(null) else self.layoutGrid();
            self.notifyGroupIndexChange();
            self.on_did_remove_group.fire(view) catch {};
            self.service.on_did_visible_editors_change.fire({}) catch {};
            if (@hasDecl(GroupView, "disposeModelListeners")) view.disposeModelListeners();
            self.service.removeGroup(view.group) catch {};
            view.deinit();
            self.allocator.destroy(view);
            return true;
        }

        /// Collapses an empty group out of the grid, keeping the last group so
        /// the part always has a target for the next editor.
        pub fn collapseView(self: *Self, view: *GroupView) bool {
            if (view.group.model.count() != 0 or self.service.count() <= 1) return false;
            return self.removeView(view);
        }

        /// Terminal capture must end before the captured group or tab is
        /// released. The part only needs the drop target's cancellation API.
        pub const IEditorDropTarget = struct {
            context: *anyopaque,
            invalidate_pane: *const fn (*anyopaque, *GroupView) void,
            invalidate_tab: *const fn (*anyopaque, *GroupView, *@import("editorPane.zig").Tab) void,
            clear_drag: *const fn (*anyopaque, bool) void,

            pub fn clearTabDrag(target: IEditorDropTarget, reset_click: bool) void {
                target.clear_drag(target.context, reset_click);
            }

            pub fn invalidateDragPane(target: IEditorDropTarget, pane: *GroupView) void {
                target.invalidate_pane(target.context, pane);
            }

            pub fn invalidateDragTab(target: IEditorDropTarget, pane: *GroupView, tab: *@import("editorPane.zig").Tab) void {
                target.invalidate_tab(target.context, pane, tab);
            }
        };

        /// Terminal adapter for the native editor-pane lifecycle. The group
        /// operations belong to EditorPart. Copies need view factories and
        /// PTY creation. A move only needs the pane disposal bindings.
        pub const TransferHost = struct {
            copy: GroupView.CopyEditorHost,
            drop_target: IEditorDropTarget,
        };

        /// Save and confirmation callbacks can outlive the originating
        /// group. Keep the editor part and its transfer bindings alive at
        /// window scope and recheck membership before dereferencing a pane.
        pub const CloseContext = struct {
            const View = *@import("editorPane.zig").Tab;

            part: *Self,
            transfer: *const TransferHost,

            pub fn isAlive(ctx: CloseContext, pane: *GroupView, tab: View) bool {
                for (ctx.part.group_views.items) |candidate| {
                    if (candidate == pane) return candidate.indexOfTab(tab) != null;
                }
                return false;
            }

            pub fn closeTab(ctx: CloseContext, pane: *GroupView, tab: View) !void {
                try ctx.part.closeEditor(pane, tab, ctx.transfer.*);
            }

            pub fn prepareDialog(ctx: CloseContext) void {
                ctx.part.cancelSashDrag();
                ctx.transfer.drop_target.clearTabDrag(true);
            }

            fn activePaneTab(ctx: CloseContext) ?View {
                const pane = ctx.part.activeView() orelse return null;
                return pane.activeTab();
            }

            pub fn restoreFocus(ctx: CloseContext) void {
                // A dialog or save can outlive the editor it was opened for.
                // Focus the currently mounted pane, including the empty group.
                if (ctx.part.activeView()) |pane| pane.focus();
            }

            pub fn reportError(ctx: CloseContext, err: anyerror) void {
                if (ctx.activePaneTab()) |tab| tab.editor.setMessage("Close failed: {s}", .{@errorName(err)});
                ctx.restoreFocus();
            }
        };

        fn focusGroupView(group: *GroupView) !void {
            if (group.activeTab()) |tab| try tab.ensureControllers();
            group.focus();
        }

        pub fn collapseGroup(self: *Self, pane: *GroupView, host: TransferHost) void {
            if (pane.group.model.count() != 0 or self.service.count() <= 1) return;
            host.drop_target.invalidateDragPane(pane);
            if (self.maximized_group == pane) self.setMaximizedGroup(null);
            _ = self.collapseView(pane);
        }

        pub fn mergeGroup(self: *Self, source: *GroupView, target: *GroupView, host: TransferHost) !void {
            if (source == target) return;
            var ordered: std.ArrayList(*@import("editorPane.zig").Tab) = .empty;
            defer ordered.deinit(self.allocator);
            try source.orderedTabs(self.allocator, &ordered);
            for (ordered.items) |tab| {
                _ = try source.moveEditor(target, tab, .{ .pinned = true, .active = true }, host.copy.lifecycle);
            }
            self.service.activateGroup(target.group);
            target.syncActivePane();
            if (source.tabs.items.len == 0) self.collapseGroup(source, host);
            try focusGroupView(target);
        }

        /// EditorGroupView close: close the model, synchronize the mounted
        /// editor pane and publish the close event while its input is alive.
        /// A native callback releases the actual view and terminal resources.
        pub fn closeEditor(self: *Self, pane: *GroupView, tab: anytype, host: TransferHost) !void {
            try self.closeEditorWithContext(pane, tab, .UNKNOWN, host);
        }

        pub fn closeEditorWithContext(self: *Self, pane: *GroupView, tab: anytype, context: editor_mod.EditorCloseContext, host: TransferHost) !void {
            host.drop_target.invalidateDragTab(pane, tab);
            const pinned = pane.group.model.isPinned(.{ .editor = tab.input });
            const result = try pane.group.model.closeEditor(tab.input, context, true) orelse return;
            _ = pane.removeTab(tab);
            pane.syncActivePane();
            self.on_did_close_editor.fire(.{
                .editor = result.editor,
                .group_id = pane.group.id,
                .index = result.editor_index,
                .sticky = result.sticky,
                .pinned = pinned,
                .context = result.context,
            }) catch {};
            host.copy.lifecycle.discard(tab);

            if (self.modal.view == pane and pane.tabs.items.len == 0) {
                const main = self.service.mainGroup();
                self.service.activateGroup(main);
                self.collapseGroup(pane, host);
                if (self.viewForGroup(main)) |view| view.focus();
                return;
            }

            // A final empty group remains as the editor surface. Otherwise
            // close an empty group and activate the most recently used
            // nonempty group, before restoring its visible editor control.
            if (pane.tabs.items.len == 0) {
                const ordered = try self.service.getGroups(self.allocator, .MOST_RECENTLY_ACTIVE);
                defer self.allocator.free(ordered);
                for (ordered) |group| {
                    if (group == pane.group) continue;
                    const candidate = self.viewForGroup(group) orelse continue;
                    if (candidate == self.modal.view or candidate.tabs.items.len == 0) continue;
                    if (self.maximized_group == pane) self.setMaximizedGroup(null);
                    self.service.activateGroup(group);
                    self.collapseGroup(pane, host);
                    break;
                }
            }
            if (self.activeView()) |view| if (view.activeTab()) |active| try active.ensureControllers();
        }

        pub fn destroyGroup(self: *Self, pane: *GroupView, host: TransferHost) void {
            host.drop_target.invalidateDragPane(pane);
            while (pane.tabs.items.len > 0) {
                const tab = pane.tabs.items[0];
                _ = pane.group.model.closeEditor(tab.input, .UNKNOWN, true) catch {};
                _ = pane.removeTab(tab);
                host.copy.lifecycle.discard(tab);
            }
            _ = self.removeView(pane);
        }

        pub fn copyGroup(self: *Self, source: *GroupView, direction: GroupDirection, host: TransferHost) !*GroupView {
            self.setMaximizedGroup(null);
            self.cancelSashDrag();
            for (source.tabs.items) |tab| {
                if (tab.diff != null) return error.SplitUnsupported;
            }
            const orientation: Orientation = switch (direction) {
                .LEFT, .RIGHT => .horizontal,
                .UP, .DOWN => .vertical,
            };
            const target = try self.splitGroup(source, orientation, direction == .LEFT or direction == .UP);
            errdefer self.destroyGroup(target, host);

            var ordered: std.ArrayList(*@import("editorPane.zig").Tab) = .empty;
            defer ordered.deinit(self.allocator);
            try source.orderedTabs(self.allocator, &ordered);
            const active_index = source.activeIndex(ordered.items);
            var copies: std.ArrayList(*@import("editorPane.zig").Tab) = .empty;
            defer copies.deinit(self.allocator);
            for (ordered.items) |tab| {
                try copies.append(self.allocator, try target.copyEditor(tab, .{ .pinned = true, .active = true }, host.copy));
            }
            if (copies.items.len > 0) {
                try target.activateTab(copies.items[@min(active_index, copies.items.len - 1)]);
            }
            try focusGroupView(target);
            return target;
        }

        pub fn mergeAllGroups(self: *Self, target: *GroupView, host: TransferHost) !void {
            for (self.group_views.items) |pane| {
                if (pane == target) continue;
                while (pane.tabs.items.len > 0) {
                    const tab = pane.tabs.items[0];
                    _ = try pane.group.model.closeEditor(tab.input, .MOVE, false);
                    _ = pane.removeTab(tab);
                    const opened = try target.group.model.openEditor(tab.input, .{ .pinned = true, .active = false });
                    if (!opened.is_new) {
                        // Target already shows this document (a split copy has a
                        // distinct input over the shared model); drop the moved view.
                        host.copy.lifecycle.discard(tab);
                        continue;
                    }
                    try target.addTab(tab);
                }
                pane.syncActivePane();
            }
            var index: usize = 0;
            while (index < self.group_views.items.len) {
                const pane = self.group_views.items[index];
                if (pane == target or pane.tabs.items.len > 0) {
                    index += 1;
                    continue;
                }
                self.collapseGroup(pane, host);
            }
            target.syncActivePane();
            if (if (self.activeView()) |view| view.activeTab() else null) |tab| try tab.ensureControllers();
        }

        pub fn splitEditor(self: *Self, source: *GroupView, direction: GroupDirection, host: TransferHost) !void {
            self.cancelSashDrag();
            self.setMaximizedGroup(null);
            host.drop_target.clearTabDrag(false);
            const tab = source.activeTab() orelse return;

            const orientation: Orientation = switch (direction) {
                .LEFT, .RIGHT => .horizontal,
                .UP, .DOWN => .vertical,
            };
            const new_first = direction == .LEFT or direction == .UP;
            const new_pane = try self.splitGroup(source, orientation, new_first);
            var keep_view = false;
            defer {
                if (!keep_view) _ = self.removeView(new_pane);
            }

            const copied = try new_pane.copyEditor(tab, .{ .pinned = true, .active = true }, host.copy);
            keep_view = true;
            try copied.ensureControllers();
            try copied.refresh();
            new_pane.focus();
        }

        /// Mount the active panes before paint and before an input target
        /// needs the updated group geometry between frames.
        pub fn prepareEditorArea(self: *Self) !void {
            const shortcuts = self.watermark_shortcuts orelse return;
            try self.layoutEditorArea(self.watermark_enabled and self.count() == 1, self.watermark_colors, shortcuts);
        }

        /// Update mounted editor panes after the native surface is sized.
        /// Only the visible group is laid out when the group is maximized.
        pub fn layoutEditorArea(self: *Self, show_tips: bool, colors: @import("editorGroupWatermark.zig").Colors, shortcuts: @import("editorGroupView.zig").WatermarkShortcuts) !void {
            if (comptime !@hasDecl(GroupView, "layoutEditorArea")) return;
            for (self.group_views.items) |pane| {
                if (@hasDecl(GroupView, "setVisible")) pane.setVisible(self.groupViewVisible(pane));
                if (self.modal.view == pane) {
                    try pane.layoutEditorArea((try self.modal.createContainer()).?, .{}, true, false, colors, shortcuts);
                    continue;
                }
                const visible = self.maximized_group == null or self.maximized_group == pane;
                try pane.layoutEditorArea(self.grid_element.?, self.base.bounds.?, visible, show_tips, colors, shortcuts);
            }
        }

        /// Updates the editor part container visibility/background and renders
        /// its outline, split dividers, and optional collapsed-sidebar sash.
        pub fn renderDecorations(
            self: *Self,
            visible: bool,
            centered: bool,
            palette: ?*const @import("../../themeColors.zig").ThemeColors,
            hover: ui.Color,
            collapsed_sash: ?ui.Rect,
        ) !void {
            const editor_bg = if (palette) |p| p.colorOr("editor.background", .{ .r = 30, .g = 30, .b = 33 }) else ui.Color{ .r = 30, .g = 30, .b = 33 };
            const editor_border = if (palette) |p| p.colorOr("editorGroup.border", .{ .r = 70, .g = 70, .b = 70 }) else ui.Color{ .r = 70, .g = 70, .b = 70 };
            const element = self.base.parent.?;
            var style = element.style();
            style.display = if (visible) null else .none;
            style.background = if (centered)
                (if (palette) |p| p.colorOr("editorPane.background", editor_bg) else editor_bg)
            else
                null;
            if (!std.meta.eql(style, element.style())) try element.setStyle(style);
            try self.renderOutline(self.sashes.hovered, .{
                .border = editor_border,
                .background = editor_bg,
                .hover = hover,
                .collapsed_sash = collapsed_sash,
            });
        }

        fn mountGroup(self: *Self, group: *GroupView, parent: *ui.Node) !void {
            try group.createContainer(parent);
            if (@hasDecl(GroupView, "attachTitleMenu")) if (self.title_host) |host| try group.attachTitleMenu(host);
        }

        const OutlineColors = struct { border: ui.Color, background: ui.Color, hover: ui.Color, collapsed_sash: ?ui.Rect = null };

        /// editorBorder.css frames the editor area once. The split tree
        /// supplies each sash inside that outline in parent-first order.
        pub fn renderOutline(self: *Self, hovered: ?*LayoutNode, colors: OutlineColors) !void {
            try self.base.beginDecorations();
            defer self.base.endDecorations();
            if (self.cell_borders or self.glyphFrame()) try self.base.decorate(self.viewport, .{ .outline = .{
                .color = colors.border,
                .background = colors.background,
                .centered = true,
            } });
            if (self.centered_view.isActive()) {
                if (self.centered_view.isSashHighlighted(.left)) try self.base.decorate(self.viewport, .{ .rule = .{
                    .edge = .left,
                    .shared = false,
                    .highlighted = true,
                    .color = colors.hover,
                    .background = colors.background,
                } });
                if (self.centered_view.isSashHighlighted(.right)) try self.base.decorate(self.viewport, .{ .rule = .{
                    .edge = .right,
                    .shared = false,
                    .highlighted = true,
                    .color = colors.hover,
                    .background = colors.background,
                } });
            }
            if (self.maximized_group == null) try self.renderDividers(self.root, hovered, colors);
            if (colors.collapsed_sash) |sash| try self.base.decorate(sash, .{ .highlight_background = colors.hover });
        }

        fn renderDividers(self: *Self, node: *LayoutNode, hovered_node: ?*LayoutNode, colors: OutlineColors) !void {
            const split = switch (node.kind) {
                .leaf => return,
                .split => |split| split,
            };
            const horizontal = split.direction == .horizontal;
            const pos = if (horizontal) split.first.rect.floatRight() else split.first.rect.floatBottom();
            const bounds = node.rect;
            if ((self.cell_borders or self.gap(split.direction, bounds) != 0) and pos > (if (horizontal) bounds.floatX() else bounds.floatY()) and pos < (if (horizontal) bounds.floatRight() else bounds.floatBottom())) {
                const hovered = hovered_node == node;
                const active = self.active_sash == node or hovered;
                const rect = if (horizontal) ui.Rect.fromFloats(pos, bounds.floatY(), 1, bounds.floatH()) else ui.Rect.fromFloats(bounds.floatX(), pos, bounds.floatW(), 1);
                try self.base.decorate(rect, .{ .rule = .{
                    .edge = if (horizontal) .left else .top,
                    .shared = true,
                    .highlighted = active,
                    .color = if (active) colors.hover else colors.border,
                    .background = colors.background,
                } });
            }
            try self.renderDividers(split.first, hovered_node, colors);
            try self.renderDividers(split.second, hovered_node, colors);
        }

        pub fn setCellBorders(self: *Self, enabled: bool) void {
            if (self.cell_borders == enabled) return;
            self.cell_borders = enabled;
            self.layoutCurrent();
        }

        // Terminal grid mutations synchronously size the retained panes,
        // as GridView does for a split, move, maximize or removal.
        fn layoutGrid(self: *Self) void {
            self.layoutCurrent();
            self.requestUpdate();
        }

        fn centeredViewMinimumWidth(context: *anyopaque) usize {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.gridMinimumWidth(@max(@as(usize, 1), ui.cell.snap(self.outer_viewport.floatH())));
        }

        fn centeredViewMaximumWidth(_: *anyopaque) usize {
            return std.math.maxInt(usize);
        }

        fn layoutCenteredView(context: *anyopaque, width: usize, height: f64, top: f64, left: f64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.layoutView(ui.Rect.fromFloats(left, top, @floatFromInt(width), height));
        }

        /// Port of `EditorPart.layout`: CenteredViewLayout receives the full
        /// editor area and calls `layoutView` with the center view rectangle.
        pub fn layout(self: *Self, rect: ui.Rect) void {
            self.outer_viewport = rect;
            self.centered_view.layout(rect.floatW(), rect.floatH(), rect.floatY(), rect.floatX()) catch {};
        }

        fn layoutCurrent(self: *Self) void {
            self.layout(self.outer_viewport);
        }

        /// Assigns rectangles to every group view and lays out its title
        /// control and active editor pane. This is the wrapped grid view
        /// callback of `CenteredViewLayout`.
        fn layoutView(self: *Self, rect: ui.Rect) void {
            self.viewport = rect;
            grid.layoutNode(*GroupView, self.root, self.contentRect(), self, gapCallback, min_pane_width);
            self.syncRects(self.root);
            if (self.maximized_group) |expanded| expanded.rect = self.contentRect();
            for (self.group_views.items) |view| {
                if (self.modal.view == view) continue;
                if (@hasDecl(GroupView, "setVisible")) view.setVisible(self.groupViewVisible(view));
                view.layout();
                if (@hasDecl(GroupView, "layoutDom")) if (self.grid_element) |parent| {
                    const visible = self.maximized_group == null or self.maximized_group == view;
                    view.layoutDom(parent, self.base.bounds orelse rect, visible) catch {};
                };
            }
            self.sashes.beginLayout(self, onSashMouse);
            defer self.sashes.endLayout();
            if (self.maximized_group == null) {
                if (self.grid_element) |parent| self.layoutDividers(parent, self.root, self.base.bounds orelse rect) catch {};
            }
            self.requestUpdate();
        }

        pub fn cancelSashDrag(self: *Self) void {
            self.centered_view.cancelSashDrag();
            self.sashes.cancel();
            self.active_sash = null;
        }

        fn onSashMouse(context: *anyopaque, node: *LayoutNode, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (event.kind == .down and event.button == .left) self.active_sash = node;
            if (self.active_sash != node) return;
            if (event.kind == .move or event.kind == .up) self.resizeSash(node, event.x, event.y);
            if (event.kind == .up or event.kind == .cancel) self.active_sash = null;
        }

        fn layoutDividers(self: *Self, parent: *ui.Node, node: *LayoutNode, origin: ui.Rect) !void {
            const split = switch (node.kind) {
                .leaf => return,
                .split => |value| value,
            };
            try self.layoutDividers(parent, split.first, origin);
            try self.layoutDividers(parent, split.second, origin);
            const rect = node.rect;
            const shared: f64 = if (self.gap(split.direction, rect) == 0) 1 else 0;
            const vertical = split.direction == .horizontal;
            const area = if (vertical)
                ui.Rect.fromFloats(split.first.rect.floatRight() - origin.floatX() - shared, rect.floatY() - origin.floatY(), 1 + shared, rect.floatH())
            else
                ui.Rect.fromFloats(rect.floatX() - origin.floatX(), split.first.rect.floatBottom() - origin.floatY() - shared, rect.floatW(), 1 + shared);
            try self.sashes.layout(self.allocator, parent, node, area, if (vertical) .vertical else .horizontal, self.sashState(split, rect));
        }

        /// Enablement for a binary split boundary. The branch minima include
        /// every leaf on that side, as the grid branch constraints do.
        fn sashState(self: *const Self, split: anytype, rect: ui.Rect) split_view.SashState {
            const horizontal = split.direction == .horizontal;
            const gutter: usize = @intFromFloat(self.gap(split.direction, rect));
            const available = (if (horizontal) rect.w.snap() else rect.h.snap()) -| gutter;
            const leaf_minimum = if (horizontal) min_pane_width else min_pane_height;
            const first_minimum = if (horizontal) split.first.minimumWidth(leaf_minimum, gutter) else split.first.minimumHeight(leaf_minimum, gutter);
            const second_minimum = if (horizontal) split.second.minimumWidth(leaf_minimum, gutter) else split.second.minimumHeight(leaf_minimum, gutter);
            if (available < first_minimum + second_minimum) return .disabled;
            return split_view.sashState(.{
                .{
                    .size = if (horizontal) split.first.rect.w.snap() else split.first.rect.h.snap(),
                    .minimum = first_minimum,
                    .maximum = available -| second_minimum,
                },
                .{
                    .size = if (horizontal) split.second.rect.w.snap() else split.second.rect.h.snap(),
                    .minimum = second_minimum,
                    .maximum = available -| first_minimum,
                },
            });
        }

        // As in EditorPart.notifyGroupIndexChange, snapshot grid order before
        // delivering model events. The modal part has its own single group.
        fn notifyGroupIndexChange(self: *Self) void {
            if (comptime !@hasDecl(GroupView, "notifyIndexChanged")) return;
            const groups = self.orderedViews(self.allocator) catch |err| {
                std.log.warn("Cannot enumerate editor groups: {s}", .{@errorName(err)});
                return;
            };
            defer self.allocator.free(groups);
            for (groups, 0..) |view, index| {
                if (view == self.modal.view) continue;
                view.notifyIndexChanged(index) catch |err| {
                    std.log.warn("Cannot update editor group index: {s}", .{@errorName(err)});
                };
            }
        }

        /// Groups in `GroupsOrder.GRID_APPEARANCE` order: depth-first over the
        /// binary split tree (first branch before second). The workbench uses
        /// this for first/last/next/previous group commands.
        pub fn orderedViews(self: *Self, allocator: Allocator) ![]*GroupView {
            var views: std.ArrayList(*GroupView) = .empty;
            errdefer views.deinit(allocator);
            try collectOrdered(GroupView, self.root, allocator, &views);
            if (self.modal.view) |modal| try views.append(allocator, modal);
            return views.toOwnedSlice(allocator);
        }

        /// Moves `source` beside `target` without destroying either view.
        /// Mirrors the terminal subset of `Grid.moveView`.
        pub fn moveGroupView(
            self: *Self,
            source: *GroupView,
            target: *GroupView,
            direction: Orientation,
            new_first: bool,
        ) !void {
            self.cancelSashDrag();
            try grid.moveRoot(*GroupView, self.allocator, &self.root, source, target, direction, new_first);
            self.layoutGrid();
            self.on_did_move_group.fire(source) catch {};
            self.notifyGroupIndexChange();
        }

        pub fn viewAt(self: *const Self, x: usize, y: usize) ?*GroupView {
            if (self.modal.view orelse self.maximized_group) |view| {
                const rect = view.rect;
                if (x >= rect.x.snap() and x < rect.right().snap() and y >= rect.y.snap() and y < rect.bottom().snap()) return view;
                return null;
            }
            for (self.group_views.items) |view| {
                const rect = view.rect;
                if (x >= rect.x.snap() and x < rect.right().snap() and
                    y >= rect.y.snap() and y < rect.bottom().snap())
                {
                    return view;
                }
            }
            return null;
        }

        /// Upstream EditorPart.getSize/setSize for the terminal binary grid.
        pub fn getSize(_: *const Self, group: *GroupView) layout_service.IViewSize {
            return .{ .width = group.rect.w.snap(), .height = group.rect.h.snap() };
        }

        pub fn setSize(self: *Self, group: *GroupView, desired: layout_service.IViewSize) void {
            if (self.maximized_group != null) return;
            const before = self.getSize(group);
            self.resizeGroupDimension(group, .horizontal, @as(isize, @intCast(desired.width)) - @as(isize, @intCast(before.width)));
            const current = self.getSize(group);
            self.resizeGroupDimension(group, .vertical, @as(isize, @intCast(desired.height)) - @as(isize, @intCast(current.height)));
        }

        /// Helix tree::transpose changes only the focused leaf's parent.
        /// The grid retains the existing child order and sash ratio.
        pub fn transposeGroup(self: *Self, group: *GroupView) void {
            var node = self.root;
            while (node.kind == .split) {
                const split = &node.kind.split;
                const child = if (grid.findLeaf(*GroupView, split.first, group) != null) split.first else split.second;
                if (child.kind == .leaf) {
                    if (child.kind.leaf != group) return;
                    split.direction = if (split.direction == .horizontal) .vertical else .horizontal;
                    self.layoutCurrent();
                    return;
                }
                node = child;
            }
        }

        const ResizeBranch = struct { node: *LayoutNode, first: bool };
        fn findResizeBranch(node: *LayoutNode, group: *GroupView, direction: Orientation) ?ResizeBranch {
            if (node.kind != .split) return null;
            const split = node.kind.split;
            const first = grid.findLeaf(*GroupView, split.first, group) != null;
            const child = if (first) split.first else split.second;
            if (findResizeBranch(child, group, direction)) |branch| return branch;
            return if (split.direction == direction) .{ .node = node, .first = first } else null;
        }

        fn resizeGroupDimension(self: *Self, group: *GroupView, direction: Orientation, delta: isize) void {
            if (delta == 0) return;
            const branch = findResizeBranch(self.root, group, direction) orelse return;
            const split = branch.node.kind.split;
            const change = if (branch.first) delta else 0 -| delta;
            const boundary = if (direction == .horizontal) split.first.rect.right().snap() else split.first.rect.bottom().snap();
            const target: usize = @intCast(@max(@as(isize, @intCast(boundary)) +| change, 0));
            self.resizeSash(branch.node, if (direction == .horizontal) target else 0, if (direction == .vertical) target else 0);
        }

        /// Starts, updates and ends a sash drag. Returns true while the pointer
        /// belongs to the sash.
        pub fn resizeSash(self: *Self, node: *LayoutNode, x: usize, y: usize) void {
            const split = switch (node.kind) {
                .split => |*value| value,
                .leaf => return,
            };
            const rect = node.rect;
            if (split.direction == .horizontal) {
                const available = rect.floatW() - self.gap(.horizontal, rect);
                if (available < 2 * min_pane_width) return;
                const target = @as(f64, @floatFromInt(x)) - rect.floatX();
                const clamped = std.math.clamp(
                    target,
                    @as(f64, @floatFromInt(min_pane_width)),
                    available - @as(f64, @floatFromInt(min_pane_width)),
                );
                split.ratio = clamped / available;
            } else {
                const available = rect.floatH() - self.gap(.vertical, rect);
                if (available < 2 * min_pane_height) return;
                const target = @as(f64, @floatFromInt(y)) - rect.floatY();
                const clamped = std.math.clamp(
                    target,
                    @as(f64, @floatFromInt(min_pane_height)),
                    available - @as(f64, @floatFromInt(min_pane_height)),
                );
                split.ratio = clamped / available;
            }
            self.layoutCurrent();
        }

        /// Gutter cells between two panes. Cell borders need none.
        pub fn gap(self: *const Self, direction: Orientation, rect: ui.Rect) f64 {
            if (self.cell_borders) return 0;
            return switch (direction) {
                .horizontal => if (rect.floatW() >= 6) 1 else 0,
                .vertical => if (rect.floatH() >= 6) 1 else 0,
            };
        }

        /// Reserve edge cells only around the entire grid. Compact terminals
        /// keep those cells available for content.
        pub fn glyphFrame(self: *const Self) bool {
            return !self.cell_borders and self.viewport.floatW() >= 24 and self.viewport.floatH() >= 14;
        }

        pub fn contentRect(self: *const Self) ui.Rect {
            const rect = self.viewport;
            if (!self.glyphFrame()) return rect;
            return ui.Rect.fromFloats(rect.floatX() + 1, rect.floatY() + 1, rect.floatW() - 2, rect.floatH() - 2);
        }

        fn gapCallback(self: *const Self, direction: Orientation, rect: ui.Rect) f64 {
            return self.gap(direction, rect);
        }

        pub fn attachWindow(self: *Self, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
            self.window = window;
            self.modal.window = window;
            if (@hasDecl(GroupView, "attachWindow")) for (self.group_views.items) |view| view.attachWindow(window);
        }

        pub fn disposeTitleMenus(self: *Self) void {
            self.title_host = null;
            if (@hasDecl(GroupView, "disposeEditorMenus")) for (self.group_views.items) |view| view.disposeEditorMenus();
        }

        pub fn setThemeColors(self: *Self, palette: ?*const @import("../../themeColors.zig").ThemeColors) void {
            self.watermark_colors = @import("editorGroupWatermark.zig").Colors.fromTheme(palette);
        }

        pub fn attachTheme(self: *Self, changes: *@import("../../themeColors.zig").ColorChanges) void {
            self.color_changes = changes;
            for (self.group_views.items) |view| view.color_changes = changes;
        }

        pub fn attachPaneRegistry(self: *Self, registry: *@import("editorPaneRegistry.zig").Registry) void {
            self.pane_registry = registry;
            for (self.group_views.items) |view| view.pane_registry = registry;
        }

        fn createView(self: *Self, group: *editor_groups.EditorGroup) !*GroupView {
            const view = try self.allocator.create(GroupView);
            errdefer self.allocator.destroy(view);
            view.* = GroupView.init(self.allocator, group);
            if (@hasField(GroupView, "group_index") and self.service.modal_group != group)
                view.group_index = self.count() - @intFromBool(self.modal.view != null);
            if (@hasField(GroupView, "pane_registry")) view.pane_registry = self.pane_registry;
            if (@hasField(GroupView, "tab_navigation")) if (self.tab_navigation) |*nav| {
                view.tab_navigation = nav;
            };
            if (@hasField(GroupView, "color_changes")) view.color_changes = self.color_changes;
            if (@hasDecl(GroupView, "attachWindow")) if (self.window) |window| view.attachWindow(window);
            errdefer view.deinit();
            const container = if (self.service.modal_group == group) try self.modal.createContainer() else self.grid_element;
            if (@hasDecl(GroupView, "createContainer")) if (container) |parent| try self.mountGroup(view, parent);
            if (@hasDecl(GroupView, "registerModelListeners")) try view.registerModelListeners();
            // The modal editor part supplies its own title policy.
            if (self.service.modal_group == group) {
                try self.modal.attach(view, self.part_configuration);
            } else if (@hasDecl(GroupView, "registerPartOptions")) {
                try view.registerPartOptions(&self.on_did_change_editor_part_options, self.part_options);
            }
            // Upstream `doCreateGroupView`: a focused group becomes the active
            // group (`doSetGroupActive`); the group view owns the focus event.
            _ = try view.on_did_focus.listen(self, onGroupDidFocus);
            try self.group_views.append(self.allocator, view);
            if (@hasDecl(GroupView, "setVisible")) view.setVisible(self.groupViewVisible(view));
            if (self.boundary_sashes) |sashes| if (@hasDecl(GroupView, "setBoundarySashes")) view.setBoundarySashes(sashes);
            return view;
        }

        fn onGroupDidFocus(view: *GroupView, self: *Self) anyerror!void {
            self.service.activateGroup(view.group);
            try self.on_did_focus.fire({});
        }

        fn syncRects(self: *const Self, node: *LayoutNode) void {
            switch (node.kind) {
                .leaf => |view| view.rect = node.rect,
                .split => |split| {
                    self.syncRects(split.first);
                    self.syncRects(split.second);
                },
            }
        }
    };
}

fn collectOrdered(comptime T: type, node: *grid.Node(*T), allocator: Allocator, views: *std.ArrayList(*T)) !void {
    switch (node.kind) {
        .leaf => |value| try views.append(allocator, value),
        .split => |split| {
            try collectOrdered(T, split.first, allocator, views);
            try collectOrdered(T, split.second, allocator, views);
        },
    }
}

const TestView = struct {
    group: *editor_groups.EditorGroup,
    rect: ui.Rect = .{},
    layouts: usize = 0,
    deinited: bool = false,
    visible: bool = true,
    boundary_sashes: ?sash_mod.IBoundarySashes = null,
    on_did_focus: Emitter(*TestView),
    tabs_mode: @import("../../../services/layout/browser/layoutService.zig").EditorTabsMode = .multiple,
    breadcrumbs: bool = true,

    pub fn applyPartOptions(self: *TestView, event: editor_options.EditorPartOptionsChange) void {
        self.tabs_mode = event.new.show_tabs;
        self.breadcrumbs = event.new.breadcrumbs_enabled;
    }

    pub fn init(allocator: Allocator, group: *editor_groups.EditorGroup) TestView {
        return .{ .group = group, .on_did_focus = Emitter(*TestView).init(allocator) };
    }

    pub fn deinit(self: *TestView) void {
        self.deinited = true;
        self.on_did_focus.deinit();
    }

    pub fn layout(self: *TestView) void {
        self.layouts += 1;
    }

    pub fn focus(self: *TestView) void {
        self.on_did_focus.fire(self) catch {};
    }

    pub fn setVisible(self: *TestView, visible: bool) void {
        self.visible = visible;
    }

    pub fn setBoundarySashes(self: *TestView, sashes: sash_mod.IBoundarySashes) void {
        self.boundary_sashes = sashes;
    }
};

const TestPart = EditorPart(TestView);

test "EditorPart: creates the first group view and lays it out" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();

    const part = try TestPart.init(allocator, service);
    defer part.deinit();

    try std.testing.expectEqual(@as(usize, 1), part.count());
    try std.testing.expectEqual(part.group_views.items[0], part.activeView().?);

    part.layout(ui.Rect.fromFloats(0, 0, 40, 10));
    try std.testing.expectEqual(@as(usize, 40), ui.cell.snap(part.group_views.items[0].rect.floatW()));
    try std.testing.expectEqual(@as(usize, 1), part.group_views.items[0].layouts);
}

test "EditorPart: modal layout hides the single editor title and breadcrumbs" {
    const service = try editor_groups.EditorGroupsService.init(std.testing.allocator, .{});
    defer service.deinit();
    const part = try TestPart.init(std.testing.allocator, service);
    defer part.deinit();
    part.modal.layoutContainer(null, 100, 40, 1);
    const view = try part.createModalEditorPart();
    try std.testing.expectEqual(.none, view.tabs_mode);
    try std.testing.expect(!view.breadcrumbs);
    try std.testing.expect(view.layouts > 0);
}

test "EditorPart: splitGroup inserts a view and removeView demotes the branch" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();

    const part = try TestPart.init(allocator, service);
    defer part.deinit();

    const first = part.group_views.items[0];
    part.layout(ui.Rect.fromFloats(0, 0, 50, 10));
    const second = try part.splitGroup(first, .horizontal, false);
    try std.testing.expectEqual(@as(usize, 2), part.count());
    try std.testing.expectEqual(second, part.activeView().?);

    try std.testing.expectEqual(@as(usize, 24), first.rect.w.snap());
    try std.testing.expectEqual(first.rect.right().snap() + 1, second.rect.x.snap());

    // The empty second group collapses and the first view is promoted.
    try std.testing.expect(part.collapseView(second));
    try std.testing.expectEqual(@as(usize, 1), part.count());
    switch (part.root.kind) {
        .leaf => |view| try std.testing.expectEqual(first, view),
        .split => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 50), first.rect.w.snap());
}

test "EditorPart: directional focus prefers the most recently active adjoining group" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();
    const part = try TestPart.init(allocator, service);
    defer part.deinit();

    const left = part.activeView().?;
    const upper_right = try part.splitGroup(left, .horizontal, false);
    const lower_right = try part.splitGroup(upper_right, .vertical, false);
    part.layout(ui.Rect.fromFloats(5, 2, 100, 30));

    service.activateGroup(upper_right.group);
    service.activateGroup(lower_right.group);
    service.activateGroup(left.group);
    try std.testing.expectEqual(lower_right, (try part.findGroup(.{ .direction = .RIGHT }, left, false)).?);
    service.activateGroup(upper_right.group);
    service.activateGroup(left.group);
    try std.testing.expectEqual(upper_right, (try part.findGroup(.{ .direction = .RIGHT }, left, false)).?);
    try std.testing.expectEqual(left, (try part.findGroup(.{ .direction = .RIGHT }, lower_right, true)).?);
}

test "EditorPart: findGroup by location follows the grid and wraps only when requested" {
    const service = try editor_groups.EditorGroupsService.init(std.testing.allocator, .{});
    defer service.deinit();
    const part = try TestPart.init(std.testing.allocator, service);
    defer part.deinit();
    const last = part.activeView().?;
    const first = try part.splitGroup(last, .horizontal, true);
    const middle = try part.splitGroup(first, .vertical, false);

    try std.testing.expectEqual(first, (try part.findGroup(.{ .location = .first }, middle, false)).?);
    try std.testing.expectEqual(last, (try part.findGroup(.{ .location = .last }, middle, false)).?);
    try std.testing.expectEqual(middle, (try part.findGroup(.{ .location = .next }, first, false)).?);
    try std.testing.expectEqual(middle, (try part.findGroup(.{ .location = .previous }, last, false)).?);
    try std.testing.expect(try part.findGroup(.{ .location = .next }, last, false) == null);
    try std.testing.expect(try part.findGroup(.{ .location = .previous }, first, false) == null);
    try std.testing.expectEqual(first, (try part.findGroup(.{ .location = .next }, last, true)).?);
    try std.testing.expectEqual(last, (try part.findGroup(.{ .location = .previous }, first, true)).?);
}

test "EditorPart: cell borders remove the gutter and expose both shared-edge cells" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 50, .rows = 10 });
    defer window.deinit();
    const root = try window.document().createElement(.div);
    window.document().setRoot(root);
    const part = try TestPart.init(allocator, service);
    defer part.deinit();

    const first = part.group_views.items[0];
    _ = try part.splitGroup(first, .horizontal, false);
    part.setCellBorders(true);
    part.layout(ui.Rect.fromFloats(0, 0, 50, 10));

    const second = part.group_views.items[1];
    try std.testing.expectEqual(first.rect.right().snap(), second.rect.x.snap());
    const boundary = first.rect.right().snap();
    part.sashes.beginLayout(part, TestPart.onSashMouse);
    try part.layoutDividers(root, part.root, .{});
    part.sashes.endLayout();
    try std.testing.expectEqual(part.root, part.sashes.target(try window.elementFromPoint(boundary, 2)).?);
    try std.testing.expectEqual(part.root, part.sashes.target(try window.elementFromPoint(boundary - 1, 2)).?);
}

test "EditorPart: sash drag clamps the split ratio to the pane minimums" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();

    const part = try TestPart.init(allocator, service);
    defer part.deinit();

    const first = part.group_views.items[0];
    _ = try part.splitGroup(first, .horizontal, false);
    part.setCellBorders(true);
    part.layout(ui.Rect.fromFloats(0, 0, 50, 10));

    part.resizeSash(part.root, 30, 2);
    try std.testing.expectEqual(@as(f64, 0.6), part.root.kind.split.ratio);
    try std.testing.expectEqual(@as(usize, 30), first.rect.w.snap());

    // Dragging past the minimum clamps to the minimum pane width.
    part.resizeSash(part.root, 1, 2);
    try std.testing.expectEqual(@as(usize, min_pane_width), first.rect.w.snap());
}

test "EditorPart: sash enablement follows pane minimums and blocks disabled drags" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 50, .rows = 10 });
    defer window.deinit();
    const doc = window.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 50 },
        .height = .{ .cells = 10 },
    });
    doc.setRoot(root);

    const part = try TestPart.init(allocator, service);
    defer part.deinit();
    const first = part.group_views.items[0];
    _ = try part.splitGroup(first, .horizontal, false);
    part.setCellBorders(true);
    part.grid_element = root;
    part.base.bounds = ui.Rect.fromFloats(0, 0, 50, 10);
    part.layout(ui.Rect.fromFloats(0, 0, 50, 10));
    const split = &part.root.kind.split;

    // First pane at its minimum: only growing it remains possible.
    split.ratio = @as(f64, @floatFromInt(min_pane_width)) / 50.0;
    part.layout(ui.Rect.fromFloats(0, 0, 50, 10));
    try std.testing.expectEqual(split_view.SashState.at_minimum, part.sashes.boundaryState(part.root).?);
    const boundary = first.rect.right().snap();
    var move: ui.MouseEvent = .{ .kind = .move, .x = boundary - 1, .y = 2 };
    _ = try window.dispatchMouseAt(&move);
    try std.testing.expectEqual(ui.Pointer.e_resize, part.sashes.pointer().?);

    var down: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = boundary - 1, .y = 2 };
    _ = try window.dispatchMouseAt(&down);
    try std.testing.expect(part.sashes.capture != null);
    try std.testing.expectEqual(part.root, part.active_sash.?);
    var blocked: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = 0, .y = 2 };
    _ = try window.dispatchMouseAt(&blocked);
    try std.testing.expectEqual(@as(usize, min_pane_width), first.rect.w.snap());
    try std.testing.expectEqual(split_view.SashState.at_minimum, part.sashes.boundaryState(part.root).?);
    var grow: ui.MouseEvent = .{ .kind = .move, .button = .left, .x = 30, .y = 2 };
    _ = try window.dispatchMouseAt(&grow);
    try std.testing.expectEqual(@as(usize, 30), first.rect.w.snap());
    try std.testing.expectEqual(split_view.SashState.enabled, part.sashes.boundaryState(part.root).?);
    var up: ui.MouseEvent = .{ .kind = .up, .button = .left, .x = 30, .y = 2 };
    _ = try window.dispatchMouseAt(&up);
    try std.testing.expect(part.sashes.capture == null);
    try std.testing.expectEqual(split_view.SashState.enabled, part.sashes.boundaryState(part.root).?);

    // Second pane at its minimum: only shrinking the first remains possible.
    split.ratio = 37.0 / 50.0;
    part.layout(ui.Rect.fromFloats(0, 0, 50, 10));
    try std.testing.expectEqual(split_view.SashState.at_maximum, part.sashes.boundaryState(part.root).?);
    move = .{ .kind = .move, .x = first.rect.right().snap() - 1, .y = 2 };
    _ = try window.dispatchMouseAt(&move);
    try std.testing.expectEqual(ui.Pointer.w_resize, part.sashes.pointer().?);

    // Both panes at their minimums: the boundary is disabled and cannot capture.
    split.ratio = 0.5;
    part.layout(ui.Rect.fromFloats(0, 0, 2 * min_pane_width, 10));
    try std.testing.expectEqual(split_view.SashState.disabled, part.sashes.boundaryState(part.root).?);
    down = .{ .kind = .down, .button = .left, .x = min_pane_width - 1, .y = 2 };
    _ = try window.dispatchMouseAt(&down);
    try std.testing.expect(part.sashes.capture == null);
    try std.testing.expect(part.active_sash == null);
    try std.testing.expectEqual(split_view.SashState.disabled, part.sashes.boundaryState(part.root).?);
}

test "EditorPart: a focused group becomes the active group" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();

    const part = try TestPart.init(allocator, service);
    defer part.deinit();

    const first = part.group_views.items[0];
    const second = try part.splitGroup(first, .horizontal, false);
    try std.testing.expectEqual(second, part.activeView().?);

    const Observer = struct {
        part: *TestPart,
        seen: ?*TestView = null,

        fn didFocus(_: void, observer: *@This()) !void {
            observer.seen = observer.part.activeView();
        }
    };
    var observer = Observer{ .part = part };
    _ = try part.on_did_focus.listen(&observer, Observer.didFocus);
    first.focus();
    try std.testing.expectEqual(first, observer.seen.?);
    try std.testing.expectEqual(first.group, service.activeGroup());
    try std.testing.expectEqual(first, part.activeView().?);

    second.focus();
    try std.testing.expectEqual(second, observer.seen.?);
    try std.testing.expectEqual(second.group, service.activeGroup());
    try std.testing.expectEqual(second, part.activeView().?);
}

test "EditorPart: part visibility, maximization and boundary sashes reach group views" {
    const allocator = std.testing.allocator;
    const service = try editor_groups.EditorGroupsService.init(allocator, .{});
    defer service.deinit();
    const part = try TestPart.init(allocator, service);
    defer part.deinit();

    const first = part.group_views.items[0];
    const second = try part.splitGroup(first, .horizontal, false);
    try std.testing.expect(first.visible);
    try std.testing.expect(second.visible);

    try part.setVisible(false);
    try std.testing.expect(!first.visible);
    try std.testing.expect(!second.visible);
    try part.setVisible(true);
    try std.testing.expect(first.visible);
    try std.testing.expect(second.visible);

    var marker: u8 = 0;
    part.setBoundarySashes(.{ .bottom = &marker });
    try std.testing.expectEqual(@intFromPtr(&marker), @intFromPtr(first.boundary_sashes.?.bottom.?));
    try std.testing.expectEqual(@intFromPtr(&marker), @intFromPtr(second.boundary_sashes.?.bottom.?));
    try std.testing.expectEqual(@intFromPtr(&marker), @intFromPtr(part.centered_view.boundary_sashes.bottom.?));

    part.setMaximizedGroup(second);
    try std.testing.expect(!first.visible);
    try std.testing.expect(second.visible);
    part.setMaximizedGroup(null);
    try std.testing.expect(first.visible);
    try std.testing.expect(second.visible);

    const third = try part.splitGroup(second, .vertical, false);
    try std.testing.expectEqual(@intFromPtr(&marker), @intFromPtr(third.boundary_sashes.?.bottom.?));
}
