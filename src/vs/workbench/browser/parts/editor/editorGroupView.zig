// Port of the portable group-view behavior of
// `src/vs/workbench/browser/parts/editor/editorGroupView.ts`.
//
// The browser group view owns the DOM container, the title/tabs control, editor
// panes and lifecycle events. This port keeps the group's model-facing state:
// the ordered tab views for the model's editors, the active tab, the group's
// cell rectangle and the terminal tab-strip hit cache. The editor pane area is
// delegated to the ported `editorPanes.zig`.
//
// Terminal adaptation: the title control is the one-cell tab strip, and each
// tab owns a persistent editor view (the pane) instead of the browser reusing
// one pane per editor type. `Tab` is therefore a comptime parameter with these
// methods:
//
//   editorInput(self: *Tab) *EditorInput
//   layoutCells(self: *Tab, width: usize, height: usize) void
//   focusEditor(self: *Tab) void
//
// The mounted group tracks focus entering an empty container. Native
// panes still report focus through the explicit EditorGroupView.focus call.
// Window keydown and Tab traversal use the focused DOM element.
//
// Tab rendering and input handling live in `editorPane.zig`, and the
// tab-strip layout/paint in `multiEditorTabsControl.zig`; this file only
// decides which tab is associated with which model editor and how the group's
// views are laid out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const Emitter = @import("../../../../base/common/event.zig").Emitter;
const EditorGroupWatermark = @import("editorGroupWatermark.zig").EditorGroupWatermark;
const editorPanes = @import("editorPanes.zig");
const group_contract = @import("editor.zig");
const title_mod = @import("editorTitleControl.zig");
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");
const editor_input = @import("../../../common/editor/editorInput.zig");
const editor_mod = @import("../../../common/editor.zig");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const file_dialogs = @import("../../../services/dialogs/browser/abstractFileDialogService.zig");
const css = @import("../../workbenchCss.zig");
const sash = @import("../../../../base/browser/ui/sash/sash.zig");

const EditorInput = editor_input.EditorInput;
const EditorsOrder = editor_mod.EditorsOrder;

pub const TabNavigation = struct {
    layout: @import("../../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService,
    editors: @import("../../../../editor/browser/services/codeEditorService.zig").ICodeEditorService,
    mode: *@import("../../../../editor/browser/config/tabFocus.zig").TabFocus,
};

pub const WatermarkShortcuts = @import("editorGroupWatermark.zig").WatermarkShortcuts;

pub const TabHit = @import("editor.zig").TabHit;

/// One cell row is the terminal title control.
pub const title_height: usize = 1;
/// One cell row is the terminal breadcrumb bar (upstream `BreadcrumbsControl.HEIGHT`).
pub const breadcrumbs_height: usize = 1;

const contextkeys = @import("../../../../platform/contextkey/common/contextkey.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;

/// EditorGroupView.registerContextKeys. The terminal has one command scope
/// and per-group title overlays. Project the active group's pane into that
/// scope, and update cross-group visibility only when visible editors change.
pub const EditorGroupContextKeys = struct {
    allocator: Allocator,
    providers: []const editor_groups.IEditorGroupContextKeyProvider,
    registered: []contextkeys.IContextKey,
    editors: @import("../../../services/editor/common/editorService.zig").IEditorService,
    active_listener: SignalSubscription = undefined,
    visible_listener: SignalSubscription = undefined,
    can_toggle_readonly: contextkeys.IContextKey,
    active_editor_pane: contextkeys.IContextKey,
    resource_scheme: contextkeys.IContextKey,
    in_multi_diff_editor: contextkeys.IContextKey,
    text_compare_editor_active: contextkeys.IContextKey,
    active_compare_editor_can_swap: contextkeys.IContextKey,
    text_compare_editor_visible: contextkeys.IContextKey,
    is_in_diff_editor: contextkeys.IContextKey,
    diff_keys: @import("../../../../editor/browser/widget/diffEditor/diffEditorWidget.zig").DiffEditorContextKeys,

    pub fn bind(self: *@This(), allocator: Allocator, keys: contextkeys.IContextKeyService, editors: @import("../../../services/editor/common/editorService.zig").IEditorService, providers: []const editor_groups.IEditorGroupContextKeyProvider) !void {
        const registered = try allocator.alloc(contextkeys.IContextKey, providers.len);
        errdefer allocator.free(registered);
        for (providers, registered, 0..) |provider, *key, index| {
            for (providers[0..index]) |previous| {
                if (std.mem.eql(u8, previous.context_key, provider.context_key)) return error.DuplicateContextKeyProvider;
            }
            key.* = try keys.createKey(provider.context_key, provider.default);
        }
        self.* = .{
            .allocator = allocator,
            .providers = providers,
            .registered = registered,
            .editors = editors,
            .diff_keys = try .init(keys),
            .can_toggle_readonly = try keys.createKey("activeEditorCanToggleReadonly", .{ .boolean = false }),
            .resource_scheme = try keys.createKey("resourceScheme", null),
            .active_editor_pane = try keys.createKey("activeEditor", .{ .string = "" }),
            .in_multi_diff_editor = try keys.createKey("inMultiDiffEditor", .{ .boolean = false }),
            .text_compare_editor_active = try keys.createKey("textCompareEditorActive", .{ .boolean = false }),
            .active_compare_editor_can_swap = try keys.createKey("activeCompareEditorCanSwap", .{ .boolean = false }),
            .text_compare_editor_visible = try keys.createKey("textCompareEditorVisible", .{ .boolean = false }),
            .is_in_diff_editor = try keys.createKey("isInDiffEditor", .{ .boolean = false }),
        };
        self.active_listener = try editors.on_did_active_editor_change.listenSignal(self, observeActiveEditor);
        errdefer self.active_listener.dispose();
        self.visible_listener = try editors.on_did_visible_editors_change.listenSignal(self, updateVisibleEditors);
        errdefer self.visible_listener.dispose();
        try self.updateVisibleEditors();
    }

    pub fn dispose(self: *@This()) void {
        self.active_listener.dispose();
        self.visible_listener.dispose();
        self.diff_keys.activate(null);
        self.allocator.free(self.registered);
    }

    fn observeActiveEditor(self: *@This()) !void {
        const pane = self.editors.activeEditorPane();
        const tab = if (pane) |p| @import("editorPane.zig").Tab.fromInterface(p) else null;
        self.diff_keys.activate(if (tab) |t| t.activeDiffWidget() else null);
        for (self.providers, self.registered) |provider, key| key.set(provider.get_group_context_key_value(pane));
        const diff = if (tab) |t| t.diff else null;
        const multi = if (tab) |t| t.isMultiDiff() else false;
        const scheme = @import("../../../common/contextkeys.zig").ResourceContextKey.scheme(if (pane) |p| p.input else null);
        if (scheme) |value| self.resource_scheme.set(.{ .string = value }) else self.resource_scheme.reset();
        self.active_editor_pane.set(.{ .string = if (pane) |p| p.getId() else "" });
        self.text_compare_editor_active.set(.{ .boolean = diff != null });
        // Snapshot panes can swap their retained sides even for read-only
        // Git resources. Only a writable file input supports toggling mode.
        self.active_compare_editor_can_swap.set(.{ .boolean = diff != null });
        self.can_toggle_readonly.set(.{ .boolean = (tab != null and tab.?.file_input != null) or (diff != null and diff.?.modified_input.fileInput() != null) });
        self.in_multi_diff_editor.set(.{ .boolean = multi });
        self.is_in_diff_editor.set(.{ .boolean = diff != null or multi });
    }

    fn updateVisibleEditors(self: *@This()) !void {
        // A retained pane can switch controls without changing its input.
        try self.observeActiveEditor();
        var inputs = self.editors.visibleEditors();
        while (inputs.next()) |input| {
            if (@import("../../../common/editor/diffEditorInput.zig").is(input) != null) {
                self.text_compare_editor_visible.set(.{ .boolean = true });
                return;
            }
        }
        self.text_compare_editor_visible.set(.{ .boolean = false });
    }
};

pub fn EditorGroupView(comptime View: type) type {
    comptime {
        if (@typeInfo(View) != .pointer) @compileError("Tab must be a pointer type");
    }

    return struct {
        const Self = @This();

        allocator: Allocator,
        group: *editor_groups.EditorGroup,
        group_index: usize = 0,
        tabs: std.ArrayList(View),
        hits: std.array_list.Managed(TabHit),
        title_control: title_mod.EditorTitleControl,
        toolbar_hits: std.array_list.Managed(title_mod.ToolbarHit),
        rect: ui.Rect = .{},
        /// The workbench reserves a breadcrumb row when `breadcrumbs.enabled`.
        breadcrumbs_visible: bool = false,
        breadcrumbs_suppressed: bool = false,
        /// `workbench.editor.showTabs`: none/single can hide the title row.
        tabs_visible: bool = true,
        /// Whether this group's part is shown. A hidden group hides its active
        /// editor pane (`IEditorGroupsView.onDidVisibilityChange`).
        visible: bool = true,
        pane_registry: ?*@import("editorPaneRegistry.zig").Registry = null,
        panes: editorPanes.EditorPanes(View) = .{},
        dom: ?GroupDom = null,
        tab_navigation: ?*const TabNavigation = null,
        /// Retained root of the tab strip's DOM subtree under `dom.title`.
        /// The tab control clears and rebuilds its children on every redraw;
        /// the node itself survives the frame so the group can move and clip
        /// with its title row.
        tab_dom_root: ?*ui.Node = null,
        watermark: ?EditorGroupWatermark = null,
        color_changes: ?*@import("../../themeColors.zig").ColorChanges = null,
        window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,
        /// Upstream `EditorGroupView.onDidFocus`. The part listens to this to
        /// make a focused group the active group (`doSetGroupActive`).
        on_did_focus: Emitter(*Self),
        on_will_move_editor: Emitter(editor_mod.IEditorWillMoveEvent),
        on_did_change_active_editor_pane: Emitter(?View),
        model_listener: ?usize = null,
        options_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
        tabs_mode: @import("../../../services/layout/browser/layoutService.zig").EditorTabsMode = .multiple,

        /// Project the title and editor areas from EditorGroupView.layout
        /// into the retained document, including groups in the modal part.
        pub fn render(pane: *Self, doc: *ui.Document, services: anytype, active_group: bool, cell_borders: bool) !void {
            const x = pane.rect.x.snap();
            const y = pane.rect.y.snap();
            const width = pane.rect.w.snap();
            const height = pane.rect.h.snap();
            if (width == 0 or height == 0) return;
            try services.tabs.renderGroup(pane, doc, &services.tabs_options, active_group, cell_borders);
            if (pane.isEmpty()) return;
            const chrome = pane.chromeHeight();
            if (chrome > height) return;
            if (chrome > pane.titleHeight()) {
                try services.breadcrumbs.drawDom(doc, pane, ui.Rect.fromFloats(@floatFromInt(x), @floatFromInt(y + pane.titleHeight()), @floatFromInt(width), 1), active_group);
            }
            if (pane.activeTab()) |active| {
                try active.paint(x, y + chrome, width, height -| chrome);
            }
        }

        pub fn tabStrip(self: *Self) group_contract.TabStrip(View) {
            return .{
                .context = self,
                .allocator = self.allocator,
                .group = self.group,
                .rect = self.rect,
                .visible = self.titleHeight() != 0,
                .title = if (self.dom) |dom| dom.title else null,
                .active = self.activeTab(),
                .ordered_tabs = struct {
                    fn read(context: *anyopaque, allocator: Allocator, result: *std.ArrayList(View)) !void {
                        const group: *Self = @ptrCast(@alignCast(context));
                        try group.orderedTabs(allocator, result);
                    }
                }.read,
                .title_control = &self.title_control,
                .toolbar_hits = &self.toolbar_hits,
                .hits = &self.hits,
                .tab_dom_root = &self.tab_dom_root,
            };
        }

        pub fn createPaneAt(self: *Self, input: *@import("../../../common/editor/editorInput.zig").EditorInput, placement: @import("editorPaneRegistry.zig").PanePlacement) !View {
            const registry = self.pane_registry orelse return error.UnknownEditorPane;
            const descriptor = registry.getEditorPane(input.type_id) orelse return error.UnknownEditorPane;
            return descriptor.createPane(input, placement);
        }

        pub fn init(allocator: Allocator, group: *editor_groups.EditorGroup) Self {
            return .{
                .allocator = allocator,
                .group = group,
                .tabs = .empty,
                .hits = std.array_list.Managed(TabHit).init(allocator),
                .title_control = .{ .allocator = allocator },
                .toolbar_hits = .init(allocator),
                .on_did_focus = Emitter(*Self).init(allocator),
                .on_will_move_editor = .init(allocator),
                .on_did_change_active_editor_pane = .init(allocator),
            };
        }

        pub fn attachTitleMenu(self: *Self, host: title_mod.Host) !void {
            self.title_control.host = host;
            try self.createEditorActions();
        }

        // Like EditorGroupView.createEditorActions, the menu needs a live
        // control for its context. An empty group has no editor actions.
        fn createEditorActions(self: *Self) !void {
            const tab = self.panes.activePane() orelse return self.title_control.clearEditorActions();
            try self.title_control.createMenu();
            if (comptime @hasField(@typeInfo(View).pointer.child, "multi_diff")) {
                if (tab.multiDiffTitleView()) |view| return self.title_control.setActiveMultiDiff(view);
            }
            if (comptime @hasField(@typeInfo(View).pointer.child, "markdown_panel")) {
                if (tab.markdown_panel != null) return self.title_control.setActiveWebview(tab.input.editor_id);
                if (tab.file_input != null and tab.diff == null) {
                    return self.title_control.setActiveText(tab.editor.model, tab.interface().custom_editor_view_type);
                }
            }
            if (comptime @hasField(@typeInfo(View).pointer.child, "diff")) {
                try self.title_control.setActiveEditor(if (tab.diff) |diff| diff.widget else null, tab.pane_id, tab.input);
            }
        }

        /// Text-backed providers switch the visible control on a retained pane.
        pub fn onDidChangePaneControl(self: *Self, tab: View) !void {
            if (self.panes.activePane() != tab) return;
            try self.createEditorActions();
            try tab.fireDidChangeControl();
            try self.on_did_change_active_editor_pane.fire(tab);
        }

        pub fn disposeEditorMenus(self: *Self) void {
            self.title_control.deinit();
            if (comptime @hasDecl(@typeInfo(View).pointer.child, "detachDiffGutterServices")) {
                for (self.tabs.items) |tab| tab.detachDiffGutterServices();
            }
        }

        pub fn registerModelListeners(self: *Self) !void {
            self.model_listener = try self.group.model.on_did_model_change.listen(self, onDidModelChange);
        }

        pub fn registerPartOptions(self: *Self, changes: *Emitter(group_contract.EditorPartOptionsChange), options: group_contract.EditorPartOptions) !void {
            self.options_listener = try changes.listenDisposable(self, onDidChangeEditorPartOptions);
            self.title_control.label_format = options.label_format;
            self.updatePartOptions(options.show_tabs, options.breadcrumbs_enabled);
        }

        fn onDidChangeEditorPartOptions(event: group_contract.EditorPartOptionsChange, self: *Self) !void {
            self.applyPartOptions(event);
        }

        pub fn applyPartOptions(self: *Self, event: group_contract.EditorPartOptionsChange) void {
            if (event.old.label_format != event.new.label_format) {
                self.title_control.clearTabLabels();
                self.title_control.label_format = event.new.label_format;
                if (self.title_control.host) |host| host.window.requestPresentation();
            }
            self.updatePartOptions(event.new.show_tabs, event.new.breadcrumbs_enabled);
            if (event.old.show_tabs != event.new.show_tabs or event.old.breadcrumbs_enabled != event.new.breadcrumbs_enabled) {
                if (self.panes.page_position != null) self.layout();
                if (self.dom) |dom| {
                    self.layoutTitle(dom);
                    if (dom.group.ownerDocument().defaultView()) |window| window.requestPresentation();
                }
            }
        }

        pub fn disposeModelListeners(self: *Self) void {
            if (self.options_listener) |listener| listener.dispose();
            self.options_listener = null;
            if (self.model_listener) |id| self.group.model.on_did_model_change.unlisten(id);
            self.model_listener = null;
        }

        fn onDidModelChange(event: @import("../../../common/editor/editorGroupModel.zig").GroupModelChangeEvent, self: *Self) !void {
            switch (event) {
                .EDITOR_OPEN, .EDITOR_CLOSE => {
                    if (event == .EDITOR_CLOSE and self.title_control.last_single_select_selected_editor == event.EDITOR_CLOSE.editor) {
                        self.title_control.last_single_select_selected_editor = null;
                    }
                    self.title_control.clearTabLabels();
                    try self.updateContainer();
                },
                .GROUP_INDEX => try self.updateContainer(),
                .EDITOR_MOVE, .EDITOR_CAPABILITIES => self.title_control.clearTabLabels(),
                .EDITOR_DIRTY => |change| try self.onDidChangeEditorDirty(change.editor),
                .EDITOR_LABEL => |change| self.onDidChangeEditorLabel(change.editor),
                else => {},
            }
        }

        fn onDidChangeEditorLabel(self: *Self, input: *EditorInput) void {
            self.title_control.updateEditorLabel(input);
        }

        // Upstream always pins a dirty editor. The title control reads the
        // group's model when it paints; it does not need a separate scan.
        fn onDidChangeEditorDirty(self: *Self, input: *@import("../../../common/editor/editorInput.zig").EditorInput) !void {
            _ = try self.group.model.pin(input);
        }

        /// Disposes the tab views, like upstream `EditorGroupView.dispose()`
        /// disposing the group's editors, then frees the registries.
        pub fn deinit(self: *Self) void {
            self.disposeModelListeners();
            if (self.watermark) |*watermark| watermark.hideShortcuts();
            self.title_control.deinit();
            self.toolbar_hits.deinit();
            if (self.dom) |dom| {
                // A tab can already belong to another group before its editor
                // instance is moved to the new group's container.
                if (dom.editor_container.firstChild()) |child| child.remove();
                dom.split_view.remove();
            }
            for (self.tabs.items) |tab| tab.deinit();
            self.panes.clearActive();
            self.on_did_focus.deinit();
            self.on_will_move_editor.deinit();
            self.on_did_change_active_editor_pane.deinit();
            self.hits.deinit();
            self.tabs.deinit(self.allocator);
        }

        pub fn createContainer(self: *Self, grid: *ui.Node) !void {
            if (self.dom != null) return;
            self.dom = try GroupDom.create(grid);
            try self.dom.?.group.addEventListener(.{ .context = self, .capture = true, .mouse_down = onContainerMouseDown, .focus_in = onContainerFocus });
            try self.dom.?.group.addEventListener(.{ .context = self, .mouse_down = onContainerMouseDown });
            if (comptime @hasDecl(@typeInfo(View).pointer.child, "hideEditorHovers")) {
                try self.dom.?.editor_container.addEventListener(.{ .context = self, .mouse_leave = onPaneLeave });
            }
            if (comptime @hasDecl(@typeInfo(View).pointer.child, "hasNativeKeyFocus")) {
                try self.dom.?.editor_container.setKeyDefaultAction(.{ .context = self, .run = onPaneTab });
            }
            if (comptime @hasDecl(@typeInfo(View).pointer.child, "dispatchEmbeddedMouse")) {
                try self.dom.?.editor_container.addEventListener(.{
                    .capture = true,
                    .context = self,
                    .mouse_down = onPaneMouse,
                    .mouse_move = onPaneMouse,
                    .mouse_up = onPaneMouse,
                    .click = onPaneMouse,
                    .dblclick = onPaneMouse,
                    .wheel = onPaneMouse,
                });
            }
            try self.updateContainer();
        }

        // Terminal adaptation of sequential browser focus. The mounted
        // control gets first refusal. At the edge of its last focus scope,
        // use the same part order as BaseFocusAction in navigationActions.ts.
        fn onPaneTab(context: *anyopaque, event: *ui.KeyEvent) bool {
            if (event.key != .tab and event.key != .backtab) return false;
            const self: *Self = @ptrCast(@alignCast(context));
            const node = event.target orelse return false;
            const tab = self.activeTab() orelse return false;
            if (!tab.hasNativeKeyFocus(node)) return false;
            const nav = self.tab_navigation orelse return tab.applyEditorInput(event);
            if (self.group.service.modal_group != null or event.mods.ctrl or event.mods.alt) return tab.applyEditorInput(event);
            const editor = nav.editors.getFocusedCodeEditor() orelse nav.editors.getActiveCodeEditor();
            const configured = if (editor) |control| control.getTabFocusMode() else false;
            if (!configured and !nav.mode.getTabFocusMode()) return tab.applyEditorInput(event);
            const direction: ui.dom.FocusDirection = if (event.key == .backtab or event.mods.shift) .backward else .forward;
            if (tab.dispatchTabFocus(event, direction)) return true;
            @import("../../actions/navigationActions.zig").focusNextOrPreviousPart(nav.layout, direction == .forward);
            if (nav.layout.hasFocus(.editor) and self.group.service.activeGroup() == self.group) {
                if (self.activeTab()) |next| next.focusTabEdge(direction);
            }
            return true;
        }

        // Only embedded surfaces still need a local event. DOM controls
        // receive the original event, including redispatch from a surface.
        fn onPaneMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            if (!event.is_trusted or event.default_prevented or !self.visible) return;
            const groups = self.group.service;
            if (groups.modal_group) |modal| if (self.group != modal) return;
            const tab = self.activeTab() orelse return;
            // Group activation can replace a descendant during capture.
            // Its retained event path still belongs to the original control.
            if (tab.pointerElement() != null) return;
            const active = groups.activeGroup() == self.group;
            if (!active and event.kind != .down and event.kind != .wheel) return;
            const container = event.current_target orelse return;
            const doc = container.ownerDocument();
            const bounds = container.boundingRect();
            if (event.kind == .down and (!active or !container.contains(doc.focusedElement()))) self.focus();
            tab.dispatchEmbeddedMouse(event, bounds);
        }

        fn onPaneLeave(context: ?*anyopaque, _: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const tab = self.activeTab() orelse return;
            if (tab.isMultiDiff()) tab.hideEditorHovers();
        }

        // Track entry into the empty group, including by Tab. Moving between
        // watermark rows is internal and does not reactivate the group.
        fn onContainerFocus(context: ?*anyopaque, event: *ui.event.FocusEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            if (self.group.model.count() != 0 or self.dom.?.group.contains(event.related_target)) return;
            self.on_did_focus.fire(self) catch {};
        }

        pub fn setEmptyGroupFocus(self: *Self, focused: bool) void {
            const dom = self.dom orelse return;
            const doc = dom.group.ownerDocument();
            if (!focused) {
                if (doc.focusedElement() == dom.group) dom.group.blur();
            } else if (self.group.model.count() == 0 and doc.focusedElement() == null) {
                _ = dom.group.focus();
            }
        }

        // Title actions and crumbs manage their own focus. Empty containers
        // take focus through the document's mouse default action.
        fn onContainerMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const tab = self.activeTab() orelse return;
            if (comptime @hasDecl(@typeInfo(View).pointer.child, "pointerElement")) {
                const after_press = if (tab.registered_pane) |pane| pane.focus_after_press else false;
                if ((event.phase == .bubble) != after_press) return;
                const element = tab.pointerElement() orelse return;
                // A press inside the already focused editor is not a new
                // group activation. Re-focusing here would blur its widget
                // and lay out the pane before the target sees the press.
                if (tab.view.dom_mouse and (element.contains(element.ownerDocument().focusedElement()) or tab.view.hasWidgetFocus() or tab.view.isFocused())) return;
                if (event.button == .left and element.contains(event.target)) self.focus();
            }
        }

        pub fn notifyIndexChanged(self: *Self, index: usize) !void {
            if (self.group_index == index) return;
            self.group_index = index;
            try self.group.model.setIndex(index);
        }

        fn updateContainer(self: *Self) !void {
            const dom = self.dom orelse return;
            if (self.group.model.count() == 0) {
                try dom.editor_container.addClass(css.editor_group.Class.empty_editor_container);
                dom.group.setFocusable(true);
                try dom.group.setTabIndex(0);
                var buffer: [64]u8 = undefined;
                const label = try std.fmt.bufPrint(&buffer, "Editor Group {d} (empty)", .{self.group_index + 1});
                try dom.group.setAttribute("aria-label", label);
            } else {
                dom.editor_container.removeClass(css.editor_group.Class.empty_editor_container);
                dom.group.setFocusable(false);
                dom.group.removeAttribute("aria-label");
                dom.group.blur();
            }
        }

        fn mountPane(self: *Self, tab: View) !void {
            if (comptime @hasDecl(@typeInfo(View).pointer.child, "mount")) {
                const dom = self.dom orelse return;
                const dimensions = self.contentDimensions();
                try tab.mount(dom.editor_container, self.rect.x.snap(), self.rect.y.snap() + self.chromeHeight(), dimensions.width, dimensions.height);
            }
        }

        pub fn layoutDom(self: *Self, grid: *ui.Node, part_bounds: ui.Rect, visible: bool) !void {
            try self.createContainer(grid);
            const dom = self.dom.?;
            if (visible) {
                if (dom.split_view.hasClass(css.splitview.Class.hidden_view)) {
                    dom.split_view.removeClass(css.splitview.Class.hidden_view);
                }
            } else {
                try dom.split_view.addClass(css.splitview.Class.hidden_view);
                return;
            }
            setStyleIfChanged(dom.split_view, .{
                .left = .{ .cells = @floatCast(self.rect.floatX() - part_bounds.floatX()) },
                .top = .{ .cells = @floatCast(self.rect.floatY() - part_bounds.floatY()) },
                .width = .{ .cells = @floatCast(self.rect.floatW()) },
                .height = .{ .cells = @floatCast(self.rect.floatH()) },
            });
            self.layoutTitle(dom);
        }

        fn layoutTitle(self: *Self, dom: GroupDom) void {
            const chrome: f64 = @floatFromInt(self.chromeHeight());
            setStyleIfChanged(dom.title, .{ .height = .{ .cells = @floatCast(chrome) } });
            setStyleIfChanged(dom.editor_container, .{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatCast(chrome) },
                .width = .{ .percent = 100 },
                .height = .{ .cells = @floatCast(@max(0, self.rect.floatH() - chrome)) },
            });
        }

        /// Upstream `onDidVisibilityChange`: forward group visibility to the
        /// editor panes so the active pane's `setEditorVisible` hook runs.
        pub fn setVisible(self: *Self, visible: bool) void {
            if (self.visible == visible) return;
            self.visible = visible;
            self.panes.setVisible(visible);
        }

        /// Upstream `EditorGroupView.setBoundarySashes`.
        pub fn setBoundarySashes(self: *Self, sashes: sash.IBoundarySashes) void {
            self.panes.setBoundarySashes(sashes);
        }

        /// Layout and mount the active editor pane into its group container.
        pub fn layoutEditorArea(
            self: *Self,
            grid: *ui.Node,
            part_bounds: ui.Rect,
            visible: bool,
            show_tips: bool,
            colors: @import("editorGroupWatermark.zig").Colors,
            shortcuts: WatermarkShortcuts,
        ) !void {
            const active = self.activeTab();
            if (self.updateBreadcrumbsVisibility()) self.layout();
            try self.layoutDom(grid, part_bounds, visible);
            if (!visible) return;
            const container = self.dom.?.editor_container;
            const width = self.rect.w.snap();
            const group_height = self.rect.h.snap();
            const height = group_height -| self.chromeHeight();
            if (self.isEmpty() and self.watermark == null) {
                self.watermark = try EditorGroupWatermark.init(self.dom.?.group);
            }
            if (self.watermark) |*watermark| {
                if (self.isEmpty() and show_tips) try watermark.showShortcuts(shortcuts) else watermark.hideShortcuts();
                watermark.layout(width, group_height, self.isEmpty(), show_tips, colors);
            }
            if (active) |tab| {
                if (width == 0 or height == 0) return;
                try self.mountPane(tab);
            } else if (container.firstChild()) |child| {
                child.remove();
            }
        }

        pub fn count(self: *const Self) usize {
            return self.tabs.items.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.tabs.items.len == 0;
        }

        /// Upstream `get activeEditor`.
        pub fn activeEditor(self: *const Self) ?*EditorInput {
            return self.group.model.activeEditor();
        }

        /// Upstream `get activeEditorPane`, adapted to the tab's persistent view.
        pub fn activeTab(self: *const Self) ?View {
            const active = self.activeEditor() orelse return null;
            return self.tabForInput(active);
        }

        pub fn tabForInput(self: *const Self, input: *EditorInput) ?View {
            for (self.tabs.items) |tab| {
                if (tab.editorInput() == input) return tab;
            }
            return null;
        }

        pub fn indexOfTab(self: *const Self, tab: View) ?usize {
            for (self.tabs.items, 0..) |candidate, index| {
                if (candidate == tab) return index;
            }
            return null;
        }

        /// Upstream `getEditors(EditorsOrder.SEQUENTIAL)` projected onto the
        /// tab views.
        pub fn orderedTabs(
            self: *const Self,
            allocator: Allocator,
            out: *std.ArrayList(View),
        ) !void {
            const editors = try self.group.model.getEditors(allocator, .SEQUENTIAL, false);
            defer allocator.free(editors);
            for (editors) |input| {
                if (self.tabForInput(input)) |tab| try out.append(allocator, tab);
            }
        }

        /// Index of the active tab in `ordered`.
        pub fn activeIndex(self: *const Self, ordered: []const View) usize {
            const active = self.activeEditor() orelse return 0;
            for (ordered, 0..) |tab, index| {
                if (tab.editorInput() == active) return index;
            }
            return 0;
        }

        /// The tab at model order `index`.
        pub fn tabAtIndex(self: *const Self, allocator: Allocator, index: usize) ?View {
            var ordered: std.ArrayList(View) = .empty;
            defer ordered.deinit(allocator);
            self.orderedTabs(allocator, &ordered) catch return null;
            if (index >= ordered.items.len) return null;
            return ordered.items[index];
        }

        /// Upstream restores the active pane and passes all editors to the title
        /// control. Terminal groups retain one tab view per supported input.
        pub fn restoreEditors(self: *Self, panes: anytype) !void {
            // Deserialization populates the group without individual editor-open events.
            try self.updateContainer();
            const editors = try self.group.model.getEditors(self.allocator, .SEQUENTIAL, false);
            defer self.allocator.free(editors);
            try self.tabs.ensureUnusedCapacity(self.allocator, editors.len);
            for (editors) |input| {
                const tab = try panes.createPane(self.allocator, input) orelse continue;
                try self.addTab(tab);
                try panes.didRestore(tab, self.group.id);
            }
        }

        /// Registers the view for an input that is already in the group model.
        /// A new active editor becomes the visible pane right away.
        pub fn attachWindow(self: *Self, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
            self.window = window;
            if (@hasDecl(@typeInfo(View).pointer.child, "attachWindow")) for (self.tabs.items) |tab| tab.attachWindow(window);
        }

        /// A terminal tab retains a mounted pane. The title control releases
        /// its UI references and the opening service releases working copies
        /// before the pane and its input are destroyed.
        pub const PaneLifecycle = struct {
            pub const Registration = struct {
                context: *anyopaque,
                configure: *const fn (*anyopaque, View) void,
                release: *const fn (*anyopaque, View) void,
            };

            pub const Tabs = struct {
                context: *anyopaque,
                closed: *const fn (*anyopaque, View) void,
            };

            registration: Registration,
            tabs: Tabs,

            fn detach(self: PaneLifecycle, tab: View) void {
                self.tabs.closed(self.tabs.context, tab);
                self.registration.release(self.registration.context, tab);
            }

            pub fn discard(self: PaneLifecycle, tab: View) void {
                self.detach(tab);
                tab.deinit();
            }
        };

        pub const CopyEditorHost = struct {
            pub const Terminal = struct {
                context: *anyopaque,
                copy: *const fn (*anyopaque, *Self, *EditorInput) anyerror!View,
            };

            lifecycle: PaneLifecycle,
            view_factory: @import("editorPane.zig").EditorViewFactory,
            async_io: std.Io,
            images: *ui.image.Runtime,
            window: *@import("../../../../base/common/windowDispatch.zig").Queue,
            terminal: Terminal,
        };

        /// Upstream copyEditor/doMoveOrCopyEditorAcrossGroups, adapted to the
        /// target's persistent editor views. The terminal editor copy retains
        /// the source document while creating a new independent view.
        pub fn copyEditor(self: *Self, tab: View, options: @import("../../../common/editor/editorGroupModel.zig").EditorOpenOptions, host: CopyEditorHost) !View {
            const TabType = @typeInfo(View).pointer.child;
            if (tab.terminal_control != null) {
                const copy = try host.terminal.copy(host.terminal.context, self, tab.input);
                if (options.index) |index| _ = try self.group.model.moveEditor(copy.input, index);
                if (options.sticky) _ = try self.group.model.stick(copy.input);
                return copy;
            }
            if (tab.file_input) |file_input| {
                const copied_input = try file_input.copyInput();
                var input_owned = true;
                errdefer if (input_owned) copied_input.deinit();
                var tab_owned: ?View = null;
                errdefer if (tab_owned) |owned| owned.deinit();

                const opened = try self.group.model.openEditor(
                    &copied_input.base,
                    options,
                );
                if (!opened.is_new) {
                    // The target already shows this document; upstream's
                    // `copyEditor` reveals that pane instead of adding a duplicate.
                    const existing = self.tabForInput(opened.editor) orelse return error.EditorAlreadyOpen;
                    copied_input.deinit();
                    input_owned = false;
                    return existing;
                }
                errdefer _ = self.group.model.closeEditor(&copied_input.base, .UNKNOWN, true) catch {};

                const copied = blk: {
                    const control = try @TypeOf(tab.editor.*).createViewFromEditor(tab.editor, tab.editor.screen_width, tab.editor.screen_height);
                    errdefer {
                        control.deinit();
                        self.allocator.destroy(control);
                    }
                    break :blk try TabType.initFromInput(host.view_factory, self.allocator, copied_input, control);
                };
                tab_owned = copied;
                input_owned = false;
                try self.finishCopiedEditor(copied, host);
                return copied;
            }

            if (tab.image_input) |image_input| {
                const copied_input = try image_input.create(self.allocator, image_input.path);
                var input_owned = true;
                errdefer if (input_owned) copied_input.dispose(copied_input.context);
                var tab_owned: ?View = null;
                errdefer if (tab_owned) |owned| owned.deinit();

                const opened = try self.group.model.openEditor(
                    copied_input.base,
                    options,
                );
                if (!opened.is_new) {
                    const existing = self.tabForInput(opened.editor) orelse return error.EditorAlreadyOpen;
                    copied_input.dispose(copied_input.context);
                    input_owned = false;
                    return existing;
                }
                errdefer _ = self.group.model.closeEditor(copied_input.base, .UNKNOWN, true) catch {};

                const dims = self.contentDimensions();
                const copied = try self.createPaneAt(copied_input.base, .{ .width = dims.width, .height = dims.height, .window = host.window });
                tab_owned = copied;
                input_owned = false;
                try self.finishCopiedEditor(copied, host);
                return copied;
            }

            // Diff/snapshot tabs own their models and inputs. Upstream copies the
            // side-by-side input; the terminal diff view is not model/view split
            // yet, so there is nothing safe to duplicate. Leave the layout
            // unchanged rather than opening an empty group.
            return error.SplitUnsupported;
        }

        pub fn finishCopiedEditor(self: *Self, tab: View, host: CopyEditorHost) !void {
            tab.setAsyncIo(host.async_io);
            tab.setImageRuntime(host.images);
            try tab.view.setStatusBarVisible(false);
            try self.addTab(tab);
            errdefer _ = self.removeTab(tab);
            const registration = host.lifecycle.registration;
            registration.configure(registration.context, tab);
            errdefer host.lifecycle.detach(tab);
            try tab.ensureControllers();
            try self.activateTab(tab);
            try tab.refresh();
        }

        /// Upstream moveEditor/doMoveOrCopyEditorAcrossGroups: open in the
        /// target before closing the source. The terminal drop target listens
        /// for the source event to release pointer capture before the open.
        pub fn moveEditor(self: *Self, dest: *Self, tab: View, options: @import("../../../common/editor/editorGroupModel.zig").EditorOpenOptions, lifecycle: PaneLifecycle) !View {
            if (self == dest) {
                if (options.index) |index| {
                    if (try self.group.model.moveEditor(tab.input, index) != null) _ = try self.group.model.pin(tab.input);
                }
                if (options.sticky) _ = try self.group.model.stick(tab.input);
                return tab;
            }
            try dest.tabs.ensureUnusedCapacity(dest.allocator, 1);
            try tab.ensureControllers();
            try self.on_will_move_editor.fire(.{
                .group_id = self.group.id,
                .editor = tab.editorInput(),
                .target = dest.group.id,
            });
            // Open first, like upstream `doMoveOrCopyEditorAcrossGroups`: when the
            // target already shows a matching input (split copies have distinct
            // inputs over one model) the model reuses that editor and the moved
            // view is disposed instead of adding a second tab for the same model.
            const opened = try dest.group.model.openEditor(
                tab.input,
                options,
            );

            if (!opened.is_new) {
                const existing = dest.tabForInput(opened.editor);
                // Split copies share one document, so discarding the moved view is
                // safe. A session-restored duplicate can own a different document;
                // never discard unsaved edits from it.
                if (existing) |target_tab| {
                    if (target_tab.editor.model != tab.editor.model and tab.editor.isDirty()) {
                        try dest.activateTab(target_tab);
                        tab.editor.setMessage(
                            "Move blocked: {s} is already open with unsaved changes in the target group",
                            .{tab.input.getName()},
                        );
                        if (!options.preserve_focus) dest.focus();
                        return target_tab;
                    }
                }
            }

            _ = try self.group.model.closeEditor(tab.input, .MOVE, false);
            _ = self.removeTab(tab);
            self.syncActivePane();
            // Moving the last active tab leaves the model without an active editor
            // even when the group still has tabs; activate one so the group keeps
            // its breadcrumb/editor chrome.
            if (self.activeTab() == null and self.tabs.items.len > 0) {
                try self.activateTab(self.tabs.items[0]);
            }

            if (!opened.is_new) {
                const existing = dest.tabForInput(opened.editor) orelse return error.EditorAlreadyOpen;
                try dest.activateTab(existing);
                // The moved view loses to the already-open tab; detach every
                // workbench registration before destroying it.
                lifecycle.discard(tab);
                if (!options.preserve_focus) dest.focus();
                return existing;
            }

            try dest.addTab(tab);
            if (!options.preserve_focus) dest.focus();
            return tab;
        }

        fn shouldConfirmClose(input: *const EditorInput) bool {
            if (input.close_handler) |handler| return handler.show_confirm(handler.context);
            return input.isDirty() and !input.isSaving();
        }

        fn isOpenedInOtherGroup(self: *Self, input: *EditorInput) bool {
            for (self.group.service.groups.items) |group| {
                if (group == self.group) continue;
                if (group.model.contains(.{ .input = input }, .{})) return true;
            }
            return false;
        }

        /// Upstream handleCloseConfirmation, with the asynchronous result
        /// delivered by the file dialog service on the window thread.
        pub fn handleCloseConfirmation(self: *Self, tab: View, dialog_service: dialogs.IDialogService, host: anytype) !void {
            const input = tab.editorInput();
            if (!shouldConfirmClose(input) or self.isOpenedInOtherGroup(input)) {
                try host.closeTab(self, tab);
                return;
            }
            host.prepareDialog();
            self.group.service.activateGroup(self.group);
            try self.activateTab(tab);
            try tab.ensureControllers();
            host.restoreFocus();

            const Confirmation = CloseConfirmation(@TypeOf(host));
            const pending = try self.allocator.create(Confirmation);
            errdefer self.allocator.destroy(pending);
            pending.* = .{ .allocator = self.allocator, .pane = self, .tab = tab, .host = host };
            _ = try file_dialogs.showSaveConfirm(self.allocator, dialog_service, &.{input.getName()}, .{
                .context = pending,
                .complete = Confirmation.complete,
                .dispose = Confirmation.dispose,
            });
        }

        /// Upstream closeEditors: confirm the entire set before closing any
        /// editor, then close inactive editors before the active editor.
        pub const CloseEditorsOptions = struct {
            preserve_focus: bool = false,
            completion: ?struct { context: *anyopaque, complete: *const fn (*anyopaque, bool) void } = null,
        };

        pub fn closeEditors(self: *Self, tabs_to_close: []const View, dialog_service: dialogs.IDialogService, host: anytype) !void {
            try self.closeEditorsWithOptions(tabs_to_close, dialog_service, host, .{});
        }

        /// Completion is called exactly once after a started operation, also
        /// when a confirmation is canceled or disposed. Allocation errors
        /// before starting the operation are returned to the caller.
        pub fn closeEditorsWithOptions(self: *Self, tabs_to_close: []const View, dialog_service: dialogs.IDialogService, host: anytype, options: CloseEditorsOptions) !void {
            if (tabs_to_close.len == 0 or dialog_service.hasDialog()) {
                if (options.completion) |completion| completion.complete(completion.context, tabs_to_close.len == 0);
                return;
            }
            for (tabs_to_close) |tab| if (tab.editorInput().hasCapability(@import("../../../common/editor.zig").EditorInputCapabilities.CannotClose)) {
                if (options.completion) |completion| completion.complete(completion.context, false);
                return;
            };
            const tabs = try self.allocator.dupe(View, tabs_to_close);
            const state = self.allocator.create(CloseEditorsOperation(@TypeOf(host))) catch |err| {
                self.allocator.free(tabs);
                return err;
            };
            state.* = .{ .allocator = self.allocator, .pane = self, .tabs = tabs, .dialog_service = dialog_service, .host = host, .options = options };
            defer state.release();
            state.confirmNext() catch |err| {
                host.reportError(err);
                state.finish(false);
            };
        }

        fn CloseEditorsOperation(comptime CloseContext: type) type {
            return struct {
                allocator: Allocator,
                pane: *Self,
                tabs: []View,
                dialog_service: dialogs.IDialogService,
                host: CloseContext,
                options: CloseEditorsOptions,
                next: usize = 0,
                refs: usize = 1,

                fn finish(self: *@This(), success: bool) void {
                    const completion = self.options.completion orelse return;
                    self.options.completion = null;
                    completion.complete(completion.context, success);
                }

                fn release(self: *@This()) void {
                    self.refs -= 1;
                    if (self.refs != 0) return;
                    self.finish(false);
                    self.allocator.free(self.tabs);
                    self.allocator.destroy(self);
                }

                fn confirmNext(self: *@This()) !void {
                    const host = self.host;
                    while (self.next < self.tabs.len) {
                        const tab = self.tabs[self.next];
                        self.next += 1;
                        if (!host.isAlive(self.pane, tab)) continue;
                        const input = tab.editorInput();
                        if (!shouldConfirmClose(input) or self.pane.isOpenedInOtherGroup(input)) continue;
                        host.prepareDialog();
                        self.pane.group.service.activateGroup(self.pane.group);
                        try self.pane.activateTab(tab);
                        try tab.ensureControllers();
                        host.restoreFocus();
                        self.refs += 1;
                        errdefer self.release();
                        _ = try file_dialogs.showSaveConfirm(self.allocator, self.dialog_service, &.{input.getName()}, .{
                            .context = self,
                            .complete = complete,
                            .dispose = dispose,
                        });
                        return;
                    }
                    try self.doCloseEditors();
                    self.finish(true);
                }

                fn complete(ptr: *anyopaque, result: dialogs.ConfirmResult) void {
                    const self: *@This() = @ptrCast(@alignCast(ptr));
                    const host = self.host;
                    const tab = self.tabs[self.next - 1];
                    if (host.isAlive(self.pane, tab)) {
                        const input = tab.editorInput();
                        if (result == .SAVE and (input.close_handler != null or shouldConfirmClose(input))) {
                            self.refs += 1;
                            input.requestSave(self.pane.group.id, .{ .context = self, .complete = saveCompleted }) catch |err| saveCompleted(self, err);
                            return;
                        }
                        if (self.pane.doHandleCloseConfirmation(tab, result)) {
                            host.restoreFocus();
                            self.finish(false);
                            return;
                        }
                    } else if (result == .CANCEL) {
                        self.finish(false);
                        return;
                    }
                    self.confirmNext() catch |err| {
                        host.reportError(err);
                        self.finish(false);
                    };
                }

                fn saveCompleted(ptr: *anyopaque, result: anyerror!bool) void {
                    const self: *@This() = @ptrCast(@alignCast(ptr));
                    defer self.release();
                    const host = self.host;
                    const tab = self.tabs[self.next - 1];
                    if (host.isAlive(self.pane, tab)) {
                        if (saveVeto(tab, result)) {
                            host.restoreFocus();
                            self.finish(false);
                            return;
                        }
                    } else if (result) |_| {} else |_| {
                        self.finish(false);
                        return;
                    }
                    self.confirmNext() catch |err| {
                        host.reportError(err);
                        self.finish(false);
                    };
                }

                fn dispose(ptr: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(ptr));
                    self.release();
                }

                fn doCloseEditors(self: *@This()) !void {
                    const host = self.host;
                    var active: ?View = null;
                    for (self.tabs) |tab| {
                        if (!host.isAlive(self.pane, tab)) continue;
                        if (self.pane.activeTab() == tab) {
                            active = tab;
                            continue;
                        }
                        try host.closeTab(self.pane, tab);
                    }
                    if (active) |tab| if (host.isAlive(self.pane, tab)) try host.closeTab(self.pane, tab);
                    if (!self.options.preserve_focus) host.restoreFocus();
                }
            };
        }

        fn CloseConfirmation(comptime CloseContext: type) type {
            return struct {
                allocator: Allocator,
                pane: *Self,
                tab: View,
                host: CloseContext,
                refs: usize = 1,

                fn complete(context: *anyopaque, result: dialogs.ConfirmResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const host = self.host;
                    if (!host.isAlive(self.pane, self.tab)) {
                        host.restoreFocus();
                        return;
                    }
                    const input = self.tab.editorInput();
                    if (result == .SAVE and (input.close_handler != null or shouldConfirmClose(input))) {
                        self.refs += 1;
                        input.requestSave(self.pane.group.id, .{ .context = self, .complete = saveCompleted }) catch |err| saveCompleted(self, err);
                        return;
                    }
                    if (self.pane.doHandleCloseConfirmation(self.tab, result)) {
                        host.restoreFocus();
                        return;
                    }
                    host.closeTab(self.pane, self.tab) catch |err| {
                        host.reportError(err);
                        return;
                    };
                    host.restoreFocus();
                }

                fn saveCompleted(context: *anyopaque, result: anyerror!bool) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    defer self.release();
                    const host = self.host;
                    if (!host.isAlive(self.pane, self.tab)) return;
                    if (saveVeto(self.tab, result)) {
                        host.restoreFocus();
                        return;
                    }
                    host.closeTab(self.pane, self.tab) catch |err| {
                        host.reportError(err);
                        return;
                    };
                    host.restoreFocus();
                }

                fn release(self: *@This()) void {
                    self.refs -= 1;
                    if (self.refs == 0) self.allocator.destroy(self);
                }

                fn dispose(context: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.release();
                }
            };
        }

        fn saveVeto(tab: View, result: anyerror!bool) bool {
            const input = tab.editorInput();
            const saved = result catch |err| {
                tab.editor.setMessage("Unable to save {s}: {s}", .{ input.getName(), @errorName(err) });
                return true;
            };
            return !saved or input.isDirty();
        }

        /// Return true if the close is vetoed. Save is delivered above by the
        /// input's completion contract. Autosave-on-focus/window change and custom async
        /// confirm are still unported; the result is rechecked after the dialog.
        fn doHandleCloseConfirmation(self: *Self, tab: View, result: dialogs.ConfirmResult) bool {
            if (result == .CANCEL) return true;
            const input = tab.editorInput();
            if (input.close_handler == null and !shouldConfirmClose(input)) return false;
            switch (result) {
                .SAVE => unreachable,
                .DONT_SAVE => {
                    // Fall back to closing the final view when disk revert
                    // fails, as in the existing terminal soft-revert boundary.
                    input.revert(self.group.id) catch return false;
                    return input.isDirty();
                },
                .CANCEL => unreachable,
            }
        }

        pub fn addTab(self: *Self, tab: View) !void {
            try self.tabs.ensureUnusedCapacity(self.allocator, 1);
            if (@hasDecl(@typeInfo(View).pointer.child, "bindTheme")) if (self.color_changes) |changes| try tab.bindTheme(changes);
            self.tabs.appendAssumeCapacity(tab);
            self.title_control.clearTabLabels();
            if (self.tabs_mode == .single) self.setTabsVisible(self.tabs.items.len > 1);
            if (@hasDecl(@typeInfo(View).pointer.child, "setControlChangeService")) tab.setControlChangeService(self.group.service);
            if (@hasDecl(@typeInfo(View).pointer.child, "attachWindow")) if (self.window) |window| tab.attachWindow(window);
            if (self.group.model.isActive(.{ .input = tab.editorInput() })) {
                self.setActivePane(tab);
            }
        }

        /// Unregisters and returns the view for `tab`; the caller owns it.
        pub fn removeTab(self: *Self, tab: View) ?View {
            const index = self.indexOfTab(tab) orelse return null;
            if (self.panes.activePane() == tab) self.setActivePane(null);
            if (@hasDecl(@typeInfo(View).pointer.child, "setControlChangeService")) tab.setControlChangeService(null);
            const removed = self.tabs.orderedRemove(index);
            self.title_control.clearTabLabels();
            if (self.tabs_mode == .single) self.setTabsVisible(self.tabs.items.len > 1);
            return removed;
        }

        /// Upstream `setActive` plus switching the visible editor pane.
        pub fn activateTab(self: *Self, tab: View) !void {
            _ = try self.group.model.setActive(tab.editorInput());
            self.setActivePane(tab);
        }

        /// Mirrors the model change after a close/move: the active pane follows
        /// the model's new active editor, or is cleared when the group empties.
        pub fn syncActivePane(self: *Self) void {
            self.setActivePane(self.activeTab());
        }

        pub fn closeEditor(self: *Self, input: *EditorInput) void {
            const pane = self.panes.activePane() orelse return;
            if (pane.editorInput() == input) self.setActivePane(null);
        }

        fn setActivePane(self: *Self, pane: ?View) void {
            const previous = self.panes.activePane();
            if (pane != previous) self.panes.hideActiveEditorPane();
            if (pane != previous) if (pane) |tab| {
                self.mountPane(tab) catch {};
                if (@hasDecl(@typeInfo(View).pointer.child, "ensureControllers")) tab.ensureControllers() catch {};
            };
            self.panes.setActive(pane);
            if (pane != previous and !self.visible) self.panes.setVisible(false);
            if (pane != previous) {
                self.createEditorActions() catch |err| {
                    std.log.warn("Editor title actions failed: {s}", .{@errorName(err)});
                };
                if (self.updateBreadcrumbsVisibility() and self.panes.page_position != null) self.layout();
            }
            if (pane != previous) {
                // doShowEditor publishes the change after opening the pane.
                // Model activation alone cannot provide an editor control.
                self.on_did_change_active_editor_pane.fire(pane) catch {};
                if (self.group.service.active == self.group) {
                    self.group.service.on_did_active_editor_change.fire(if (pane) |tab| tab.editorInput() else null) catch {};
                }
                self.group.service.on_did_visible_editors_change.fire({}) catch {};
            }
        }

        pub fn interface(self: *Self) editor_groups.IEditorGroup {
            return .{
                .context = self,
                .id = self.group.id,
                .focus_fn = struct {
                    fn focus(context: *anyopaque) void {
                        const view: *Self = @ptrCast(@alignCast(context));
                        view.focus();
                    }
                }.focus,
                .count_fn = struct {
                    fn count(context: *anyopaque) usize {
                        const view: *Self = @ptrCast(@alignCast(context));
                        return view.group.model.count();
                    }
                }.count,
                .active_index_fn = struct {
                    fn activeIndex(context: *anyopaque) ?usize {
                        const view: *Self = @ptrCast(@alignCast(context));
                        return view.group.model.indexOf(.{ .input = view.group.model.activeEditor() orelse return null });
                    }
                }.activeIndex,
                .get_editor_by_index = struct {
                    fn get(context: *anyopaque, index: usize) ?*EditorInput {
                        const view: *Self = @ptrCast(@alignCast(context));
                        return view.group.model.getEditorByIndex(index);
                    }
                }.get,
                .get_selected_editors = struct {
                    fn get(context: *anyopaque, allocator: std.mem.Allocator) ![]*EditorInput {
                        const view: *Self = @ptrCast(@alignCast(context));
                        return view.group.model.selectedEditors(allocator);
                    }
                }.get,
                .open_editor = struct {
                    fn open(context: *anyopaque, input: *EditorInput) !void {
                        const view: *Self = @ptrCast(@alignCast(context));
                        const tab = view.tabForInput(input) orelse return;
                        try view.activateTab(tab);
                        if (@hasDecl(@typeInfo(View).pointer.child, "ensureControllers")) try tab.ensureControllers();
                        view.focus();
                        if (@hasDecl(@typeInfo(View).pointer.child, "refresh")) try tab.refresh();
                    }
                }.open,
            };
        }

        /// Focus the pane or empty group before notifying the part. A DOM
        /// transition into the group already fires through onContainerFocus.
        pub fn focus(self: *Self) void {
            if (self.activeTab()) |tab| {
                tab.focusEditor();
            } else if (self.dom) |dom| {
                const entering = !dom.group.contains(dom.group.ownerDocument().focusedElement());
                if (dom.group.focus() and entering) return;
            }
            self.on_did_focus.fire(self) catch {};
        }

        /// Upstream `layout(pagePosition)`: assign the group rectangle and lay
        /// out the title control, the breadcrumb bar and the visible editor
        /// pane. Panes activated later re-use this position.
        pub fn updatePartOptions(self: *Self, show_tabs: @import("../../../services/layout/browser/layoutService.zig").EditorTabsMode, breadcrumbs_enabled: bool) void {
            self.tabs_mode = show_tabs;
            self.setTabsVisible(switch (show_tabs) {
                .none => false,
                .single => self.tabs.items.len > 1,
                .multiple => true,
            });
            self.setBreadcrumbsVisible(breadcrumbs_enabled);
            _ = self.updateBreadcrumbsVisibility();
        }

        fn updateBreadcrumbsVisibility(self: *Self) bool {
            const previous = self.breadcrumbs_suppressed;
            if (@hasField(@typeInfo(View).pointer.child, "terminal_control")) {
                self.breadcrumbs_suppressed = if (self.activeTab()) |tab| tab.terminal_control != null or tab.text_editor_header != null or tab.markdown_panel != null else false;
            }
            return previous != self.breadcrumbs_suppressed;
        }

        pub fn layout(self: *Self) void {
            const width = @max(self.rect.w.snap(), 1);
            const height = @max(self.rect.h.snap() -| self.chromeHeight(), 1);
            self.panes.layout(.{ .width = width, .height = height });
        }

        /// Rows owned by the title control above the editor content.
        pub fn titleHeight(self: *const Self) usize {
            return if (self.tabs_visible) title_height else 0;
        }

        pub fn contentDimensions(self: *const Self) struct { width: usize, height: usize } {
            return .{ .width = @max(self.rect.w.snap(), 1), .height = @max(self.rect.h.snap() -| self.chromeHeight(), 1) };
        }
        pub fn chromeHeight(self: *const Self) usize {
            return self.titleHeight() + if (self.breadcrumbsVisible()) breadcrumbs_height else 0;
        }

        pub fn breadcrumbsVisible(self: *const Self) bool {
            return self.breadcrumbs_visible and !self.breadcrumbs_suppressed;
        }

        pub fn setTabsVisible(self: *Self, visible: bool) void {
            self.tabs_visible = visible;
        }

        pub fn setBreadcrumbsVisible(self: *Self, visible: bool) void {
            self.breadcrumbs_visible = visible;
        }
    };
}

const GroupDom = struct {
    split_view: *ui.Node,
    group: *ui.Node,
    title: *ui.Node,
    editor_container: *ui.Node,

    fn create(grid: *ui.Node) !GroupDom {
        const doc = grid.ownerDocument();
        const split_view = try doc.createElement(.div);
        errdefer split_view.remove();
        try split_view.addClass(css.splitview.Class.split_view_view);
        _ = try grid.appendChild(split_view);
        const group = try doc.createElement(.div);
        _ = try split_view.appendChild(group);
        try group.addClass(css.editor_group.Class.editor_group_container);
        try group.setStyle(.{ .position = .relative });
        const title = try doc.createElement(.div);
        _ = try group.appendChild(title);
        try title.addClass(css.editor_group.Class.title);
        const editor_container = try doc.createElement(.div);
        _ = try group.appendChild(editor_container);
        return .{ .split_view = split_view, .group = group, .title = title, .editor_container = editor_container };
    }
};

fn setStyleIfChanged(node: *ui.Node, style: ui.Style) void {
    if (!std.meta.eql(node.style(), style)) node.setStyle(style) catch {};
}

const TestInput = struct {
    base: EditorInput,
    id: []const u8,

    fn create(allocator: Allocator, id: []const u8) !*TestInput {
        const input = try allocator.create(TestInput);
        input.* = .{
            .base = EditorInput.init(allocator, "test.editorInput"),
            .id = id,
        };
        input.base.impl = input;
        input.base.matches_fn = matches;
        return input;
    }

    fn deinit(self: *TestInput) void {
        self.base.deinit();
        self.base.allocator.destroy(self);
    }

    fn matches(base: *EditorInput, other: *EditorInput) bool {
        const self: *TestInput = @ptrCast(@alignCast(base.impl.?));
        const other_input: *TestInput = @ptrCast(@alignCast(other.impl.?));
        return std.mem.eql(u8, "test.editorInput", other.type_id) and
            std.mem.eql(u8, self.id, other_input.id);
    }
};

const TestTab = struct {
    input: *TestInput,
    layouts: usize = 0,
    focuses: usize = 0,
    width: usize = 0,
    height: usize = 0,
    visible: bool = false,
    boundary_sashes: ?sash.IBoundarySashes = null,

    pub fn editorInput(self: *TestTab) *EditorInput {
        return &self.input.base;
    }

    pub fn layoutCells(self: *TestTab, width: usize, height: usize) void {
        self.layouts += 1;
        self.width = width;
        self.height = height;
    }

    pub fn focusEditor(self: *TestTab) void {
        self.focuses += 1;
    }

    pub fn setVisible(self: *TestTab, visible: bool) void {
        self.visible = visible;
    }

    pub fn setBoundarySashes(self: *TestTab, sashes: sash.IBoundarySashes) void {
        self.boundary_sashes = sashes;
    }

    pub fn deinit(self: *TestTab) void {
        _ = self;
    }
};

fn testGroup(allocator: Allocator) !*editor_groups.EditorGroupsService {
    return editor_groups.EditorGroupsService.init(allocator, .{});
}

test "EditorGroupView: registers tabs in model order and tracks the active tab" {
    const allocator = std.testing.allocator;
    const service = try testGroup(allocator);
    const group = service.activeGroup();

    const first = try TestInput.create(allocator, "first");
    defer first.deinit();
    const second = try TestInput.create(allocator, "second");
    defer second.deinit();
    // The model unlistens from its inputs, so dispose it before the inputs.
    defer service.deinit();

    var first_tab = TestTab{ .input = first };
    var second_tab = TestTab{ .input = second };
    const View = EditorGroupView(*TestTab);
    var view = View.init(allocator, group);
    defer view.deinit();

    _ = try group.model.openEditor(&first.base, .{ .pinned = true, .active = true });
    try view.addTab(&first_tab);
    _ = try group.model.openEditor(&second.base, .{ .pinned = true, .active = false });
    try view.addTab(&second_tab);

    try std.testing.expectEqual(@as(usize, 2), view.count());
    try std.testing.expectEqual(&first_tab, view.activeTab().?);

    var ordered: std.ArrayList(*TestTab) = .empty;
    defer ordered.deinit(allocator);
    try view.orderedTabs(allocator, &ordered);
    try std.testing.expectEqual(@as(usize, 2), ordered.items.len);
    try std.testing.expectEqual(&first_tab, ordered.items[0]);
    try std.testing.expectEqual(&second_tab, ordered.items[1]);
    try std.testing.expectEqual(@as(usize, 0), view.activeIndex(ordered.items));
    try std.testing.expectEqual(&second_tab, view.tabAtIndex(allocator, 1).?);
}

test "EditorGroupView: activation switches the visible pane and lays it out" {
    const allocator = std.testing.allocator;
    const service = try testGroup(allocator);
    const group = service.activeGroup();

    const input = try TestInput.create(allocator, "only");
    defer input.deinit();
    // The model unlistens from its inputs, so dispose it before the input.
    defer service.deinit();
    var tab = TestTab{ .input = input };
    const View = EditorGroupView(*TestTab);
    var view = View.init(allocator, group);
    defer view.deinit();

    _ = try group.model.openEditor(&input.base, .{ .pinned = true, .active = true });
    view.rect = ui.Rect.fromFloats(0, 0, 40, 10);
    view.layout();
    try view.addTab(&tab);

    // addTab lays out the pane once for the new active editor at the recorded
    // page position.
    try std.testing.expectEqual(@as(usize, 1), tab.layouts);
    try std.testing.expectEqual(@as(usize, 40), tab.width);
    try std.testing.expectEqual(@as(usize, 9), tab.height);

    view.layout();
    try std.testing.expectEqual(@as(usize, 2), tab.layouts);

    _ = try view.activateTab(&tab);
    try std.testing.expectEqual(@as(usize, 3), tab.layouts);
    try std.testing.expectEqual(&tab, view.panes.activePane().?);
}

test "EditorGroupView: removing the active tab clears the pane and sync follows the model" {
    const allocator = std.testing.allocator;
    const service = try testGroup(allocator);
    const group = service.activeGroup();

    const first = try TestInput.create(allocator, "first");
    defer first.deinit();
    const second = try TestInput.create(allocator, "second");
    defer second.deinit();
    // The model unlistens from its inputs, so dispose it before the inputs.
    defer service.deinit();
    var first_tab = TestTab{ .input = first };
    var second_tab = TestTab{ .input = second };

    const View = EditorGroupView(*TestTab);
    var view = View.init(allocator, group);
    defer view.deinit();

    _ = try group.model.openEditor(&first.base, .{ .pinned = true, .active = true });
    try view.addTab(&first_tab);
    _ = try group.model.openEditor(&second.base, .{ .pinned = true, .active = false });
    try view.addTab(&second_tab);
    try view.activateTab(&second_tab);
    try std.testing.expectEqual(&second_tab, view.panes.activePane().?);

    _ = try group.model.closeEditor(&second.base, .UNKNOWN, true);
    try std.testing.expectEqual(&second_tab, view.removeTab(&second_tab).?);
    try std.testing.expect(view.panes.activePane() == null);

    view.syncActivePane();
    try std.testing.expectEqual(&first_tab, view.panes.activePane().?);
}

test "EditorGroupView: focus forwards to the active pane and fires onDidFocus" {
    const allocator = std.testing.allocator;
    const service = try testGroup(allocator);
    const group = service.activeGroup();

    const input = try TestInput.create(allocator, "focus");
    defer input.deinit();
    // The model unlistens from its inputs, so dispose it before the input.
    defer service.deinit();
    var tab = TestTab{ .input = input };
    const View = EditorGroupView(*TestTab);
    var view = View.init(allocator, group);
    defer view.deinit();

    _ = try group.model.openEditor(&input.base, .{ .pinned = true, .active = true });
    try view.addTab(&tab);

    var focused: usize = 0;
    _ = try view.on_did_focus.listen(&focused, struct {
        fn cb(_: *View, count: *usize) anyerror!void {
            count.* += 1;
        }
    }.cb);

    view.focus();
    try std.testing.expectEqual(@as(usize, 1), tab.focuses);
    try std.testing.expectEqual(@as(usize, 1), focused);

    // An empty group still fires the focus event; only the pane focus is skipped.
    const other = try testGroup(allocator);
    defer other.deinit();
    var empty = View.init(allocator, other.activeGroup());
    defer empty.deinit();
    var empty_focused: usize = 0;
    _ = try empty.on_did_focus.listen(&empty_focused, struct {
        fn cb(_: *View, count: *usize) anyerror!void {
            count.* += 1;
        }
    }.cb);
    empty.focus();
    try std.testing.expectEqual(@as(usize, 1), empty_focused);
}

test "EditorGroupView: visibility and boundary sashes reach the active pane" {
    const allocator = std.testing.allocator;
    const service = try testGroup(allocator);
    const group = service.activeGroup();
    const first = try TestInput.create(allocator, "first");
    defer first.deinit();
    const second = try TestInput.create(allocator, "second");
    defer second.deinit();
    defer service.deinit();

    var first_tab = TestTab{ .input = first };
    var second_tab = TestTab{ .input = second };
    const View = EditorGroupView(*TestTab);
    var view = View.init(allocator, group);
    defer view.deinit();

    _ = try group.model.openEditor(&first.base, .{ .pinned = true, .active = true });
    try view.addTab(&first_tab);
    try std.testing.expect(first_tab.visible);
    _ = try group.model.openEditor(&second.base, .{ .pinned = true, .active = false });
    try view.addTab(&second_tab);
    try std.testing.expect(!second_tab.visible);

    view.setVisible(false);
    try std.testing.expect(!first_tab.visible);
    // Activating a pane while the group is hidden must not show it.
    try view.activateTab(&second_tab);
    try std.testing.expect(!second_tab.visible);
    view.setVisible(true);
    try std.testing.expect(second_tab.visible);

    var marker: u8 = 0;
    view.setBoundarySashes(.{ .top = &marker });
    try std.testing.expectEqual(@intFromPtr(&marker), @intFromPtr(second_tab.boundary_sashes.?.top.?));
}
