// Port of `src/vs/editor/browser/widget/multiDiffEditor/multiDiffEditorWidgetImpl.ts`.
// The compressed scroll view drives typed bindings and retained header/body
// painting. Terminal input supplies integral dimensions and scroll deltas.
// The Git pager's commit preamble is not a comparison. Helix endpoints
// use the same file reveal, expansion and focus path as adjacent changes.
// For explicit reveals, translate the inner editor's scroll into the
// measured item's logical coordinates in place of browser overflow scrolling.
const std = @import("std");
const editor_view = @import("../codeEditor/terminalEditorView.zig");
const View = editor_view.IEditorView;
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const scroll_mod = @import("compressedVirtualizedScrollView.zig");
const layout_mod = @import("compressedVirtualizedScrollLayout.zig");
const item_template = @import("diffEditorItemTemplate.zig");
const vm = @import("virtualizedItemManager.zig");
const model = @import("multiDiffEditorViewModel.zig");
const variants = @import("multiDiffEditorOptions.zig");
const common = @import("../../../common/multiDiffEditor.zig");
const Selection = @import("../../../common/core/selection.zig").Selection;
const Range = @import("../../../common/core/range.zig").Range;
const OffsetRange = @import("../../../common/core/ranges/offsetRange.zig").OffsetRange;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const theme_service = @import("../../../../platform/theme/common/themeService.zig");
const editor_theme = @import("../../../common/editorTheme.zig");
const DiffWordWrap = @import("../diffEditor/diffEditorOptions.zig").DiffWordWrap;
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const runOnChangeModule = @import("../../../../base/common/observableInternal/utils/runOnChange.zig");
const observableSignalModule = @import("../../../../base/common/observableInternal/observables/observableSignal.zig");
const observableModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");

/// Upstream layout debug DTO. Allocated URI labels and item arrays belong
/// to the caller's arena; the live scroll layout is never retained by a log.
pub const IMultiDiffEditorLayoutDebugState = struct {
    scrollLeft: usize,
    scrollDimensions: scroll_mod.ScrollDimensions,
    layout: Layout,
    geometryEdit: ?GeometryEdit,
    items: []const Item,
    pub const Layout = struct {
        revision: layout_mod.LayoutRevision,
        scrollTop: usize,
        logicalScrollHeight: usize,
        scrollHeight: usize,
        renderedHeight: usize,
        leadingScrollSlack: usize,
        trailingScrollSlack: usize,
        contentViewport: layout_mod.LogicalRange,
        renderedViewport: OffsetRange,
        hiddenContentHeightAboveViewport: usize,
    };
    pub const GeometryEdit = struct {
        fromRevision: layout_mod.LayoutRevision,
        toRevision: layout_mod.LayoutRevision,
        edits: []const layout_mod.ISizeEdit,
        anchorKind: @FieldType(scroll_mod.ICompressedVirtualizedGeometryEdit, "anchorKind"),
        anchorOffset: isize,
        mappedAnchorOffset: isize,
        anchorViewportOffset: isize,
        desiredScrollTop: usize,
        appliedScrollTop: usize,
        leadingScrollSlack: usize,
        trailingScrollSlack: usize,
    };
    pub const Item = struct {
        key: []const u8,
        label: []const u8,
        originalUri: ?[]const u8,
        modifiedUri: ?[]const u8,
        collapsed: bool,
        hasTemplate: bool,
        verticalState: struct { contentHeight: usize, itemViewportOffset: usize },
        maxScroll: usize,
        layout: layout_mod.ICompressedVirtualizedItemLayout,
    };
};

pub const IMultiDiffDocState = struct { key: []u8, collapsed: bool, selections: ?[]Selection };
pub const IMultiDiffEditorViewState = struct {
    allocator: Allocator,
    scrollState: scroll_mod.ScrollPosition,
    docStates: []IMultiDiffDocState,
    activeDiffItemKey: ?[]u8,
    pub fn deinit(self: *IMultiDiffEditorViewState) void {
        for (self.docStates) |state| {
            self.allocator.free(state.key);
            if (state.selections) |selections| self.allocator.free(selections);
        }
        self.allocator.free(self.docStates);
        if (self.activeDiffItemKey) |key| self.allocator.free(key);
    }
    pub fn clone(self: IMultiDiffEditorViewState, allocator: Allocator) !IMultiDiffEditorViewState {
        const states = try allocator.alloc(IMultiDiffDocState, self.docStates.len);
        var initialized: usize = 0;
        errdefer {
            for (states[0..initialized]) |state| {
                allocator.free(state.key);
                if (state.selections) |selections| allocator.free(selections);
            }
            allocator.free(states);
        }
        for (self.docStates, states) |state, *dest| {
            const key = try allocator.dupe(u8, state.key);
            errdefer allocator.free(key);
            dest.* = .{ .key = key, .collapsed = state.collapsed, .selections = if (state.selections) |values| try allocator.dupe(Selection, values) else null };
            initialized += 1;
        }
        return .{ .allocator = allocator, .scrollState = self.scrollState, .docStates = states, .activeDiffItemKey = if (self.activeDiffItemKey) |key| try allocator.dupe(u8, key) else null };
    }
};

const PaddingItem = struct {
    height: usize = 0,
    change: *observableSignalModule.ObservableSignal(void),
    fn interface(self: *PaddingItem) scroll_mod.ICompressedVirtualizedScrollItem {
        return .{ .context = self, .size = size, .max_scroll = maxScroll, .on_did_change = self.change, .render = render, .hide = hide };
    }
    fn size(context: *anyopaque) usize {
        const self: *PaddingItem = @ptrCast(@alignCast(context));
        return self.height;
    }
    fn maxScroll(_: *anyopaque) usize {
        return 0;
    }
    fn render(_: *anyopaque, _: OffsetRange, _: usize, _: usize, _: OffsetRange, _: scroll_mod.ICompressedVirtualizedScrollItemContext) !void {}
    fn hide(_: *anyopaque) void {}
};

pub const MultiDiffEditorWidgetImpl = struct {
    const Self = @This();
    const Template = item_template.DiffEditorItemTemplate;
    pub const Binding = Template.Binding;
    pub const Widget = Template.Widget;
    pub const Host = Template.Host;
    pub const Manager = vm.VirtualizedItemManager(model.DocumentDiffItemViewModel, Binding, Template);

    allocator: Allocator,
    io: std.Io,
    host: Host,
    queue: *dispatch.Queue,
    config: item_template.Configuration,
    variant: variants.MultiDiffEditorVariant,
    scroll_view: *scroll_mod.CompressedVirtualizedScrollView,
    manager: *Manager,
    padding: PaddingItem,
    model: ?*model.MultiDiffEditorViewModel = null,
    hovered_item: ?*model.DocumentDiffItemViewModel = null,
    items_listener: ?*runOnChangeModule.RunOnChange(void, void) = null,
    active_listener: ?*runOnChangeModule.RunOnChange(void, void) = null,
    loading_listener: ?*runOnChangeModule.RunOnChange(void, void) = null,
    context_keys_listener: ?usize = null,
    layout_listener: ?usize = null,
    active_control_observable: *observableModule.ObservableValue(?*Widget, void),
    visible_items_observable: *observableModule.ObservableValue([]*model.DocumentDiffItemViewModel, void),
    preserve_focus_on_load: bool = false,
    initialized_active: bool = false,
    focused: bool = false,
    origin_x: usize = 0,
    origin_y: usize = 0,
    scrollbar_drag: bool = false,
    focus_transition: bool = false,
    pending_state: ?IMultiDiffEditorViewState = null,
    pending_scroll: ?scroll_mod.ScrollPosition = null,
    pending_dimensions: ?scroll_mod.ScrollDimensions = null,
    last_error: ?anyerror = null,
    body: ViewBody = .{},
    background: ViewBody = .{},
    on_did_change_layout: Emitter(void),
    on_did_change_active_control: Emitter(void),

    pub fn create(allocator: Allocator, io: std.Io, queue: *dispatch.Queue, host: Host, variant: variants.MultiDiffEditorVariant) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        const scroll_view = try scroll_mod.CompressedVirtualizedScrollView.create(allocator, queue, null);
        errdefer scroll_view.destroy();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .queue = queue,
            .host = host,
            .variant = variant,
            .config = .{ .variant = variants.getMultiDiffEditorVariantConfiguration(variant) },
            .scroll_view = scroll_view,
            .manager = undefined,
            .padding = .{ .change = try observableSignalModule.observableSignal(void, allocator, "MultiDiffEditor.paddingChanged", null) },
            .on_did_change_layout = .init(allocator),
            .on_did_change_active_control = .init(allocator),
            .active_control_observable = try observableModule.observableValue(?*Widget, void, allocator, "MultiDiffEditorWidget.activeControl", null, null),
            .visible_items_observable = try observableModule.observableValue([]*model.DocumentDiffItemViewModel, void, allocator, "MultiDiffEditorWidget.visibleItems", &.{}, null),
        };
        self.visible_items_observable.dispose_value = disposeVisibleItems;
        errdefer self.padding.change.destroy();
        errdefer self.active_control_observable.destroy();
        errdefer self.visible_items_observable.destroy();
        errdefer self.on_did_change_layout.deinit();
        errdefer self.on_did_change_active_control.deinit();
        try self.body.mount(host.parent);
        errdefer self.body.deinit();
        try self.background.mount(self.body.element.?);
        errdefer self.background.deinit();
        self.manager = try Manager.create(allocator, .{
            .context = self,
            .get_id = getItemId,
            .get_template_id = getTemplateId,
            .get_unbound_size = getUnboundSize,
            .on_unbound_change = getUnboundChange,
            .create_template = createTemplate,
            .on_will_unbind = onWillUnbind,
            .on_did_change_control = onBindingControlChanged,
            .on_unexpected_error = onUnexpectedError,
        }, scroll_view);
        errdefer self.manager.destroy();
        self.manager.trailing_item = self.padding.interface();
        self.layout_listener = try scroll_view.on_did_change_layout.listen(self, onLayoutChanged);
        errdefer scroll_view.on_did_change_layout.unlisten(self.layout_listener.?);
        try self.manager.setItems(&.{});
        return self;
    }

    pub fn destroy(self: *Self) void {
        self.finishScrollbarDrag();
        self.setFocused(false) catch {};
        self.detachModel();
        if (self.layout_listener) |id| self.scroll_view.on_did_change_layout.unlisten(id);
        self.manager.destroy();
        self.background.deinit();
        self.body.deinit();
        self.scroll_view.destroy();
        self.padding.change.destroy();
        self.active_control_observable.destroy();
        self.visible_items_observable.destroy();
        self.on_did_change_layout.deinit();
        self.on_did_change_active_control.deinit();
        self.clearPendingRestorationState();
        self.allocator.destroy(self);
    }
    fn detachModel(self: *Self) void {
        self.leaveEditorHover();
        if (self.model) |value| {
            if (self.items_listener) |listener| listener.destroy();
            if (self.active_listener) |listener| listener.destroy();
            if (self.loading_listener) |listener| listener.destroy();
            if (self.context_keys_listener) |id| if (value.model.on_did_change_context_keys) |changed| changed.unlisten(id);
        }
        self.context_keys_listener = null;
        self.items_listener = null;
        self.active_listener = null;
        self.loading_listener = null;
        self.model = null;
    }
    pub fn clearPendingRestorationState(self: *Self) void {
        if (self.pending_state) |*state| state.deinit();
        self.pending_state = null;
        self.pending_scroll = null;
        self.pending_dimensions = null;
    }
    pub fn setViewModel(self: *Self, value: ?*model.MultiDiffEditorViewModel, preserve_focus: bool, state: ?IMultiDiffEditorViewState) !void {
        self.preserve_focus_on_load = preserve_focus;
        const model_changed = self.model != value;
        if (model_changed) {
            try self.setFocused(false);
            self.detachModel();
            try self.manager.setItems(&.{});
            self.model = value;
            self.initialized_active = false;
            if (value) |source| {
                self.items_listener = try runOnChangeModule.runOnChange(void, void, self.allocator, source.on_did_change_items.observable(), self, onItemsChangedSignal);
                self.active_listener = try runOnChangeModule.runOnChange(void, void, self.allocator, source.on_did_change_active_item.observable(), self, onActiveChangedSignal);
                self.loading_listener = try runOnChangeModule.runOnChange(void, void, self.allocator, source.on_did_change_loading.observable(), self, onLoadingChangedSignal);
                if (source.model.on_did_change_context_keys) |changed| self.context_keys_listener = try changed.listen(self, onContextKeysChanged);
            }
        }
        self.clearPendingRestorationState();
        if (state) |saved| {
            self.pending_state = try saved.clone(self.allocator);
            self.pending_scroll = saved.scrollState;
        }
        try self.updateItems();
        self.refreshVisibleItems();
        self.refreshActiveControl();
        if (!model_changed) if (state) |saved| try self.setViewState(saved);
    }
    fn onItemsChangedSignal(self: *Self, _: void, _: void, _: []const void) !void {
        try self.updateItems();
        self.refreshVisibleItems();
        self.refreshActiveControl();
    }
    fn onContextKeysChanged(_: void, self: *Self) !void {
        try self.on_did_change_layout.fire({});
    }
    pub fn getContextKey(self: *const Self, key: []const u8) ?@import("../../../../platform/contextkey/common/contextkey.zig").ContextKeyValue {
        return if (self.model) |source| source.model.getContextKey(key) else null;
    }
    fn onLoadingChangedSignal(self: *Self, _: void, _: void, _: []const void) !void {
        self.finishRestoredDocs();
        try self.on_did_change_layout.fire({});
    }
    fn finishRestoredDocs(self: *Self) void {
        if (self.model) |value| if (!value.isLoading()) {
            if (self.pending_state) |*state| state.deinit();
            self.pending_state = null;
        };
    }
    fn onActiveChangedSignal(self: *Self, _: void, _: void, _: []const void) !void {
        for (self.manager.items) |managed| if (managed.binding()) |binding| try binding.template.updateHeader(binding.item);
        self.refreshActiveControl();
        try self.on_did_change_active_control.fire({});
        try self.on_did_change_layout.fire({});
    }
    fn onBindingControlChanged(context: *anyopaque, item: *model.DocumentDiffItemViewModel) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.model) |value| if (value.activeDiffItem() == item) {
            self.refreshActiveControl();
            try self.on_did_change_active_control.fire({});
        };
    }
    fn updateItems(self: *Self) !void {
        self.leaveEditorHover();
        const items = if (self.model) |value| value.items() else &.{};
        self.scroll_view.beginUpdate();
        var ended = false;
        errdefer if (!ended) self.scroll_view.endUpdate() catch {};
        if (self.pending_state) |state| for (items) |item| {
            const existing = for (self.manager.items) |managed| {
                if (managed.item == item) break true;
            } else false;
            if (!existing) try self.applyDocState(item, state);
        };
        try self.manager.setItems(items);
        ended = true;
        try self.scroll_view.endUpdate();
        if (self.model) |value| {
            if (self.pending_state) |state| if (state.activeDiffItemKey) |key| {
                if (self.findItem(key)) |item| {
                    try value.setActive(item);
                    if (!self.preserve_focus_on_load) try self.focusItem(item);
                    self.initialized_active = true;
                }
            };
            if (!self.initialized_active and items.len != 0) {
                self.initialized_active = true;
                if (value.activeDiffItem() == null) {
                    if (self.pending_state != null) {
                        try value.setActive(items[0]);
                    } else {
                        try self.goToFile(0, true, !self.preserve_focus_on_load);
                    }
                }
            }
        }
        try self.applyPendingScroll();
        // A focused pane can receive its first documents asynchronously or
        // lose the active file when its SCM group refreshes.
        if (self.focused and items.len != 0) {
            const source = self.model.?;
            if (source.focusedDiffItem() == null) try self.focusItem(source.activeDiffItem() orelse items[0]);
        }
        self.finishRestoredDocs();
    }
    fn getItemId(_: *anyopaque, item: *model.DocumentDiffItemViewModel) []const u8 {
        return std.mem.asBytes(&item.identity);
    }
    fn getTemplateId(_: *anyopaque, _: *model.DocumentDiffItemViewModel) []const u8 {
        return "diffEditor";
    }
    fn getUnboundSize(context: *anyopaque, item: *model.DocumentDiffItemViewModel) usize {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.config.unboundSize(item);
    }
    fn getUnboundChange(_: *anyopaque, item: *model.DocumentDiffItemViewModel) anyerror!*observableSignalModule.ObservableSignal(void) {
        return item.change;
    }
    fn createTemplate(context: *anyopaque, _: []const u8) !*Template {
        const self: *Self = @ptrCast(@alignCast(context));
        var host = self.host;
        host.parent = self.body.element.?;
        const template = try Template.create(self.allocator, self.io, &self.config, self.queue, host);
        template.header_action = .{ .context = self, .run = onHeaderAction };
        return template;
    }
    fn saveTemplateData(self: *Self, binding: *Binding) !void {
        const selections = if (binding.editor) |editor| try editor.modified_editor.getSelections() else null;
        defer if (selections) |values| self.allocator.free(values);
        try binding.item.setLastTemplateData(binding.getExpandedContentHeight(), selections);
    }
    fn onWillUnbind(context: *anyopaque, binding: *Binding) void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.hovered_item == binding.item) self.hovered_item = null;
        // A layout notification can synchronously query the focused editor
        // while the SCM source is replacing its documents. Drop the borrowed
        // control before the pooled template detaches the old model.
        if (binding.editor != null and self.activeControl() == binding.editor)
            self.active_control_observable.set(null, null, null);
        self.saveTemplateData(binding) catch |err| {
            self.last_error = err;
        };
    }
    fn onUnexpectedError(context: *anyopaque, err: anyerror) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.last_error = err;
    }
    fn onLayoutChanged(_: void, self: *Self) !void {
        for (self.manager.items) |managed| if (managed.binding()) |binding| binding.setScrollLeft(self.scroll_view.scroll_left);
        try self.applyPendingScroll();
        self.refreshActiveControl();
        self.refreshVisibleItems();
        try self.on_did_change_layout.fire({});
    }

    pub fn getLayoutDebugState(self: *const Self, a: Allocator) !IMultiDiffEditorLayoutDebugState {
        const current_layout = self.scroll_view.layout;
        const entries = self.manager.items;
        if (entries.len > current_layout.items.len) return error.LayoutNotReady;
        const items = try a.alloc(IMultiDiffEditorLayoutDebugState.Item, entries.len);
        for (entries, items, current_layout.items[0..entries.len]) |entry, *item, geometry| {
            const doc = entry.item.documentDiffItem;
            const uri = if (doc.modified) |side| side.uri else if (doc.original) |side| side.uri else null;
            const label = if (uri) |resource| blk: {
                const path = try std_uri.path(resource, a);
                const name = std.fs.path.basename(path);
                if (name.len > 0) break :blk name;
                if (resource.host) |host| break :blk try host.toRawMaybeAlloc(a);
                break :blk resource.scheme;
            } else "<none>";
            item.* = .{
                .key = try a.dupe(u8, entry.item.getKey()),
                .label = try a.dupe(u8, label),
                .originalUri = if (doc.original) |side| try std_uri.encodedResource(a, side.uri) else null,
                .modifiedUri = if (doc.modified) |side| try std_uri.encodedResource(a, side.uri) else null,
                .collapsed = entry.item.collapsed(),
                .hasTemplate = entry.binding() != null,
                .verticalState = .{ .contentHeight = entry.size(), .itemViewportOffset = geometry.scrollOffset },
                .maxScroll = entry.maxScroll(),
                .layout = geometry,
            };
        }
        return .{
            .scrollLeft = self.scroll_view.scroll_left,
            .scrollDimensions = self.scroll_view.scroll_dimensions,
            .layout = .{
                .revision = current_layout.revision,
                .scrollTop = current_layout.scrollTop,
                .logicalScrollHeight = current_layout.logicalScrollHeight,
                .scrollHeight = current_layout.scrollHeight,
                .renderedHeight = current_layout.renderedHeight,
                .leadingScrollSlack = current_layout.leadingScrollSlack,
                .trailingScrollSlack = current_layout.trailingScrollSlack,
                .contentViewport = current_layout.contentViewport,
                .renderedViewport = current_layout.renderedViewport,
                .hiddenContentHeightAboveViewport = current_layout.hiddenContentHeightAboveViewport,
            },
            .geometryEdit = if (self.scroll_view.last_geometry_edit) |geometry| .{
                .fromRevision = geometry.fromRevision,
                .toRevision = geometry.toRevision,
                .edits = try a.dupe(layout_mod.ISizeEdit, geometry.edits),
                .anchorKind = geometry.anchorKind,
                .anchorOffset = geometry.anchorOffset,
                .mappedAnchorOffset = geometry.mappedAnchorOffset,
                .anchorViewportOffset = geometry.anchorViewportOffset,
                .desiredScrollTop = geometry.desiredScrollTop,
                .appliedScrollTop = geometry.appliedScrollTop,
                .leadingScrollSlack = geometry.leadingScrollSlack,
                .trailingScrollSlack = geometry.trailingScrollSlack,
            } else null,
            .items = items,
        };
    }

    pub fn layout(self: *Self, width: usize, height: usize) !void {
        self.config.width = width;
        // The terminal scrollbar owns the rightmost column, like the
        // upstream SmoothScrollableElement.
        const content_width = width -| 1;
        try self.scroll_view.setDimensions(content_width, height, 0);
    }
    pub fn setPaddingBottom(self: *Self, height: usize) !void {
        if (self.padding.height == height) return;
        self.padding.height = height;
        self.padding.change.trigger(null, null);
    }
    pub fn setThemeColors(self: *Self, theme: ?theme_service.IColorTheme) !void {
        self.config.theme = theme;
        for (self.manager.items) |managed| if (managed.binding()) |binding| try binding.updateOptions();
        try self.scroll_view.invalidateLayout();
    }
    pub fn setDiffLayoutOptions(self: *Self, mode: item_template.ViewMode, wrap: ?DiffWordWrap) !void {
        self.config.render_side_by_side = mode != .inline_view;
        self.config.use_inline_when_limited = mode == .automatic;
        if (wrap) |value| self.config.word_wrap = value;
        for (self.manager.items) |managed| if (managed.binding()) |binding| try binding.updateOptions();
        try self.scroll_view.invalidateLayout();
    }
    pub fn setRenderSideBySide(self: *Self, side_by_side: bool) !void {
        try self.setDiffLayoutOptions(if (side_by_side) .side_by_side else .inline_view, null);
    }
    pub fn collapseAll(self: *Self) !void {
        const value = self.model orelse return;
        self.scroll_view.beginUpdate();
        const result = value.collapseAll();
        const ended = self.scroll_view.endUpdate();
        try result;
        try ended;
    }
    pub fn expandAll(self: *Self) !void {
        const value = self.model orelse return;
        self.scroll_view.beginUpdate();
        const result = value.expandAll();
        const ended = self.scroll_view.endUpdate();
        try result;
        try ended;
    }
    pub fn allCollapsed(self: *const Self) bool {
        for (self.manager.items) |managed| if (!managed.item.collapsed()) return false;
        return true;
    }
    pub fn bindingFor(self: *const Self, item: *model.DocumentDiffItemViewModel) ?*Binding {
        for (self.manager.items) |managed| if (managed.item == item) return managed.binding();
        return null;
    }

    /// The native equivalent of the visible inner editor controls, not
    /// the offscreen keep-alive or merely resolved document models.
    pub fn collectVisibleTextResources(self: *const Self, allocator: Allocator, result: *std.ArrayList(std.Uri)) !void {
        for (self.manager.items, 0..) |managed, index| {
            if (index >= self.scroll_view.layout.items.len) break;
            if (self.scroll_view.layout.items[index].visibility != .visible or managed.item.collapsed()) continue;
            const binding = managed.binding() orelse continue;
            const editor = binding.editor orelse continue;
            try result.append(allocator, editor.original_editor.model.uri());
            try result.append(allocator, editor.modified_editor.model.uri());
        }
    }
    /// The file list selection follows the active visible item, otherwise
    /// the topmost visible diff. The compressed layout owns visibility.
    pub fn currentVisibleItem(self: *const Self) ?*model.DocumentDiffItemViewModel {
        const active = if (self.model) |value| value.activeDiffItem() else null;
        var first: ?*model.DocumentDiffItemViewModel = null;
        for (self.visibleItems()) |item| {
            if (item == active) return item;
            if (first == null) first = item;
        }
        return first orelse active;
    }
    fn disposeVisibleItems(_: ?*anyopaque, allocator: Allocator, value: []*model.DocumentDiffItemViewModel) void {
        if (value.len > 0) allocator.free(value);
    }

    pub fn visibleItems(self: *const Self) []*model.DocumentDiffItemViewModel {
        return self.visible_items_observable.get();
    }

    pub fn visibleItemsObservable(self: *Self) @import("../../../../base/common/observableInternal/base.zig").Observable([]*model.DocumentDiffItemViewModel) {
        return self.visible_items_observable.observable();
    }

    fn refreshVisibleItems(self: *Self) void {
        var items: std.ArrayList(*model.DocumentDiffItemViewModel) = .empty;
        for (self.manager.items, 0..) |managed, index| {
            if (index >= self.scroll_view.layout.items.len) break;
            if (self.scroll_view.layout.items[index].visibility != .visible) continue;
            items.append(self.allocator, managed.item) catch {
                items.deinit(self.allocator);
                return;
            };
        }
        const owned = items.toOwnedSlice(self.allocator) catch {
            items.deinit(self.allocator);
            return;
        };
        self.visible_items_observable.set(owned, null, null);
    }

    pub fn activeControl(self: *Self) ?*Widget {
        return self.active_control_observable.get();
    }

    pub fn activeControlObservable(self: *Self) @import("../../../../base/common/observableInternal/base.zig").Observable(?*Widget) {
        return self.active_control_observable.observable();
    }

    fn refreshActiveControl(self: *Self) void {
        const value = self.model orelse {
            self.active_control_observable.set(null, null, null);
            return;
        };
        const active = value.activeDiffItem() orelse {
            self.active_control_observable.set(null, null, null);
            return;
        };
        const binding = self.bindingFor(active) orelse {
            self.active_control_observable.set(null, null, null);
            return;
        };
        self.active_control_observable.set(binding.editor, null, null);
    }
    pub fn getViewState(self: *Self, allocator: Allocator) !IMultiDiffEditorViewState {
        if (self.pending_state) |state| return state.clone(allocator);
        const states = try allocator.alloc(IMultiDiffDocState, self.manager.items.len);
        var initialized: usize = 0;
        errdefer {
            for (states[0..initialized]) |state| {
                allocator.free(state.key);
                if (state.selections) |selections| allocator.free(selections);
            }
            allocator.free(states);
        }
        for (self.manager.items, states) |managed, *state| {
            const item = managed.item;
            if (managed.binding()) |binding| try self.saveTemplateData(binding);
            const key = try allocator.dupe(u8, item.key);
            errdefer allocator.free(key);
            const selections = if (item.lastTemplateData().selections) |values| try allocator.dupe(Selection, values) else null;
            state.* = .{ .key = key, .collapsed = item.collapsed(), .selections = selections };
            initialized += 1;
        }
        const active = if (self.model) |value| value.activeDiffItem() else null;
        return .{ .allocator = allocator, .scrollState = self.scroll_view.getScrollPosition(), .docStates = states, .activeDiffItemKey = if (active) |item| try allocator.dupe(u8, item.key) else null };
    }
    pub fn setViewState(self: *Self, state: IMultiDiffEditorViewState) !void {
        self.clearPendingRestorationState();
        self.pending_state = try state.clone(self.allocator);
        self.pending_scroll = state.scrollState;
        self.scroll_view.beginUpdate();
        for (self.manager.items) |managed| self.applyDocState(managed.item, state) catch |err| {
            self.scroll_view.endUpdate() catch {};
            return err;
        };
        try self.scroll_view.endUpdate();
        if (state.activeDiffItemKey) |key| if (self.findItem(key)) |item| try item.setActive();
        try self.applyPendingScroll();
        self.finishRestoredDocs();
    }
    fn applyDocState(self: *Self, item: *model.DocumentDiffItemViewModel, state: IMultiDiffEditorViewState) !void {
        for (state.docStates) |saved| {
            if (!std.mem.eql(u8, saved.key, item.key)) continue;
            try item.setCollapsed(saved.collapsed);
            try item.setLastTemplateData(item.lastTemplateData().expandedContentHeight, saved.selections);
            if (self.bindingFor(item)) |binding| if (binding.editor) |editor| if (saved.selections) |selections| try editor.modified_editor.setSelections(selections);
            break;
        }
    }
    fn findItem(self: *Self, key: []const u8) ?*model.DocumentDiffItemViewModel {
        const value = self.model orelse return null;
        for (value.items()) |item| if (std.mem.eql(u8, item.key, key)) return item;
        return null;
    }
    fn applyPendingScroll(self: *Self) !void {
        const pending = self.pending_scroll orelse return;
        const dims = self.scroll_view.scroll_dimensions;
        if (self.pending_dimensions != null and std.meta.eql(self.pending_dimensions.?, dims)) return;
        self.pending_dimensions = dims;
        try self.scroll_view.setScrollPosition(@intCast(pending.scrollTop), @intCast(pending.scrollLeft));
        const top = @min(pending.scrollTop, dims.scrollHeight -| dims.height);
        const left = @min(pending.scrollLeft, dims.scrollWidth -| dims.width);
        if (top == pending.scrollTop and left == pending.scrollLeft) self.pending_scroll = null;
    }
    pub fn setScrollState(self: *Self, top: ?isize, left: ?isize) !void {
        self.pending_scroll = null;
        self.pending_dimensions = null;
        try self.scroll_view.setScrollPosition(top, left);
    }
    fn uriEquals(self: *Self, a: ?std.Uri, b: ?std.Uri) !bool {
        if (a == null or b == null) return a == null and b == null;
        const a_key = try std_uri.resourceKey(self.allocator, a.?);
        defer self.allocator.free(a_key);
        const b_key = try std_uri.resourceKey(self.allocator, b.?);
        defer self.allocator.free(b_key);
        return std.mem.eql(u8, a_key, b_key);
    }
    pub fn reveal(self: *Self, resource: common.IMultiDiffResourceId, range: ?Range) !void {
        for (self.manager.items, 0..) |managed, index| {
            const item = managed.item.documentDiffItem;
            const original = if (item.original) |source| source.uri else null;
            const modified = if (item.modified) |source| source.uri else null;
            if (try self.uriEquals(original, resource.original) and try self.uriEquals(modified, resource.modified)) {
                try self.revealIndex(index);
                if (self.focused) try self.focusItem(managed.item);
                if (range) |r| if (managed.binding()) |binding| if (binding.editor) |editor| {
                    const target = if (resource.original != null) editor.original_editor else editor.modified_editor;
                    _ = target.revealRange(r, .Center);
                    try binding.highlightRange(target, r);
                    try self.revealItemOffset(index, target.scrollTop());
                };
                return;
            }
        }
        return error.DiffResourceNotFound;
    }
    fn revealIndex(self: *Self, index: usize) !void {
        const item = self.manager.items[index].item;
        try item.setActive();
        self.pending_scroll = null;
        self.pending_dimensions = null;
        try self.revealItemOffset(index, 0);
    }
    fn revealItemOffset(self: *Self, index: usize, offset: usize) !void {
        // The initial reveal may clamp against an unmounted item's estimated
        // height. Once mounted, its header can still be below the viewport
        // top. The editor's scrollTop is relative to that item.
        const range = self.scroll_view.layout.items[index].contentRange;
        try self.scroll_view.setLogicalScrollPosition(@intCast(range.start + offset));
    }
    pub fn goToNextChange(self: *Self) !void {
        try self.navigateToChange(true);
    }
    pub fn goToPreviousChange(self: *Self) !void {
        try self.navigateToChange(false);
    }
    pub fn goToChangeBoundary(self: *Self, last: bool) !void {
        const items = self.manager.items;
        for (0..items.len) |offset| {
            const index = if (last) items.len - 1 - offset else offset;
            const item = items[index].item;
            if (item.documentDiffItem.is_preamble or item.isBinary()) continue;
            const state = item.diffEditorViewModel.stateRef() orelse continue;
            if (state.mappings.len != 0) return self.goToFile(index, !last, true);
        }
    }
    fn navigateToChange(self: *Self, next: bool) !void {
        if (self.manager.items.len == 0) return;
        const value = self.model orelse return;
        const index = for (self.manager.items, 0..) |managed, i| {
            if (managed.item == value.activeDiffItem()) break i;
        } else {
            if (self.manager.items[0].item.documentDiffItem.is_preamble) return self.goToChangeBoundary(false);
            return self.goToFile(0, true, true);
        };
        const item = self.manager.items[index].item;
        if (item.collapsed()) try item.setCollapsed(false);
        if (self.bindingFor(item)) |binding| if (binding.editor) |editor| {
            const pos = editor.modified_editor.modelCursorPosition().lineNumber;
            for (editor.state().?.mappings) |mapping| {
                const modified = mapping.line_range_mapping.modified;
                if ((next and modified.startLineNumber > pos) or (!next and modified.endLineNumberExclusive <= pos)) {
                    _ = if (next) editor.nextChange() else editor.previousChange();
                    try self.syncInnerScroll(binding, editor.modified_editor.scrollTop());
                    return;
                }
            }
        };
        const count = self.manager.items.len;
        const adjacent = if (next) (index + 1) % count else (index + count - 1) % count;
        if (self.manager.items[adjacent].item.documentDiffItem.is_preamble)
            return self.goToChangeBoundary(!next);
        try self.goToFile(adjacent, next, true);
    }
    fn goToFile(self: *Self, index: usize, first: bool, focus: bool) !void {
        const item = self.manager.items[index].item;
        if (item.collapsed()) try item.setCollapsed(false);
        try self.revealIndex(index);
        if (self.bindingFor(item)) |binding| {
            if (binding.editor) |editor| {
                const mappings = editor.state().?.mappings;
                if (mappings.len != 0) {
                    if (first) {
                        try editor.revealFirstDiff();
                    } else {
                        const last = mappings[mappings.len - 1].line_range_mapping.modified;
                        const line = @min(last.startLineNumber, editor.modifiedModel().getLineCount());
                        try editor.modified_editor.setPosition(.{ .lineNumber = line, .column = 1 });
                        _ = editor.modified_editor.revealRange(Range.init(line, 1, line, 1), .Center);
                    }
                    try self.revealItemOffset(index, editor.modified_editor.scrollTop());
                }
            }
            if (focus) try self.focusItem(item);
        }
    }
    /// Modal editor commands can move the cursor without dispatching a
    /// native key to the inner view. Propagate their scroll just like a key.
    pub fn syncScrollAfterInput(self: *Self) !void {
        const source = self.model orelse return;
        const binding = self.bindingFor(source.focusedDiffItem() orelse return) orelse return;
        const editor = binding.editor orelse return;
        editor.syncScrollAfterInput();
        try self.syncInnerScroll(binding, editor.focusedEditor().scrollTop());
    }
    fn syncInnerScroll(self: *Self, binding: *Binding, actual_top: usize) !void {
        if (actual_top == binding.scroll_offset) return;
        const delta = @as(isize, @intCast(actual_top)) - @as(isize, @intCast(binding.scroll_offset));
        try self.setScrollState(@as(isize, @intCast(self.scroll_view.getScrollPosition().scrollTop)) + delta, null);
    }
    pub fn setFocused(self: *Self, value: bool) !void {
        if (self.focus_transition) return;
        self.focused = value;
        const source = self.model orelse return;
        if (value) {
            if (source.activeDiffItem()) |item| {
                const header = if (self.bindingFor(item)) |binding| binding.hasHeaderFocus() else false;
                try self.focusItemWithHeader(item, header);
            }
        } else if (source.focusedDiffItem()) |item| {
            self.focus_transition = true;
            defer self.focus_transition = false;
            const binding = self.bindingFor(item);
            if (binding) |b| {
                b.blurHeader();
                if (b.editor) |editor| editor.setEditorFocused(false);
            }
            try item.setFocused(false);
            if (binding) |b| {
                try b.updateToolbarVisibility();
                try b.context.notifyChanged();
            }
        }
    }
    fn focusItem(self: *Self, item: *model.DocumentDiffItemViewModel) !void {
        return self.focusItemWithHeader(item, false);
    }
    fn focusItemWithHeader(self: *Self, item: *model.DocumentDiffItemViewModel, header: bool) !void {
        if (self.focus_transition) return;
        self.focus_transition = true;
        defer self.focus_transition = false;
        const value = self.model orelse return;
        if (value.focusedDiffItem()) |old| {
            if (old != item) {
                const old_binding = self.bindingFor(old);
                if (old_binding) |binding| {
                    binding.blurHeader();
                    if (binding.editor) |editor| editor.setEditorFocused(false);
                }
                try old.setFocused(false);
                if (old_binding) |binding| {
                    try binding.updateToolbarVisibility();
                    try binding.context.notifyChanged();
                }
            }
        }
        try item.setFocused(true);
        self.focused = true;
        if (self.bindingFor(item)) |binding| {
            try binding.updateToolbarVisibility();
            if (header or item.collapsed()) {
                if (!binding.hasHeaderFocus()) _ = binding.focusHeader(false);
                if (binding.editor) |editor| editor.setEditorFocused(false);
            } else {
                binding.blurHeader();
                if (binding.editor) |editor| {
                    editor.setEditorFocused(true);
                    editor.focusedView().focusEditor();
                }
            }
        }
    }
    fn moveHeaderTab(self: *Self, item: *model.DocumentDiffItemViewModel, direction: ui.dom.FocusDirection) !bool {
        if (direction == .forward and !item.collapsed()) {
            try self.focusItem(item);
            if (self.bindingFor(item)) |binding| if (binding.editor) |editor| editor.focusTabEdge(direction);
            return true;
        }
        const index = for (self.manager.items, 0..) |managed, i| {
            if (managed.item == item) break i;
        } else return false;
        const next = if (direction == .forward) index + 1 else if (index > 0) index - 1 else return false;
        if (next >= self.manager.items.len) return false;
        const adjacent = self.manager.items[next].item;
        try self.revealIndex(next);
        if (direction == .backward and !adjacent.collapsed()) {
            try self.focusItem(adjacent);
            if (self.bindingFor(adjacent)) |binding| if (binding.editor) |editor| editor.focusTabEdge(direction);
        } else if (self.bindingFor(adjacent)) |binding| {
            _ = binding.focusHeader(direction == .backward);
            try self.focusItemWithHeader(adjacent, true);
        }
        return true;
    }
    pub fn focusTabEdge(self: *Self, direction: ui.dom.FocusDirection) !bool {
        if (self.manager.items.len == 0) return false;
        const index = if (direction == .forward) 0 else self.manager.items.len - 1;
        const item = self.manager.items[index].item;
        try self.revealIndex(index);
        const binding = self.bindingFor(item) orelse return false;
        if (direction == .backward and !item.collapsed()) {
            try self.focusItem(item);
            if (binding.editor) |editor| editor.focusTabEdge(direction);
        } else {
            _ = binding.focusHeader(direction == .backward);
            try self.focusItemWithHeader(item, true);
        }
        return true;
    }

    pub fn dispatchTabFocus(self: *Self, event: *ui.KeyEvent, direction: ui.dom.FocusDirection) !bool {
        const value = self.model orelse return false;
        const item = value.activeDiffItem() orelse return self.focusTabEdge(direction);
        const binding = self.bindingFor(item) orelse return self.focusTabEdge(direction);
        if (binding.hasHeaderFocus()) return self.dispatchKey(event);
        if (!item.collapsed()) if (binding.editor) |editor| {
            if (editor.dispatchTabFocus(event, direction)) return true;
        };
        if (direction == .backward) {
            _ = binding.focusHeader(true);
            try self.focusItemWithHeader(item, true);
            return true;
        }
        const index = for (self.manager.items, 0..) |managed, i| {
            if (managed.item == item) break i;
        } else return false;
        if (index + 1 >= self.manager.items.len) return false;
        try self.revealIndex(index + 1);
        const adjacent = self.manager.items[index + 1].item;
        if (self.bindingFor(adjacent)) |next| {
            _ = next.focusHeader(false);
            try self.focusItemWithHeader(adjacent, true);
            return true;
        }
        return false;
    }

    pub fn dispatchKey(self: *Self, event: *ui.KeyEvent) !bool {
        const value = self.model orelse return false;
        const item = value.activeDiffItem() orelse return false;
        if (self.bindingFor(item)) |binding| {
            if (binding.hasHeaderFocus()) {
                const result = binding.dispatchHeaderKey(event);
                if (result.leave) |direction| return self.moveHeaderTab(item, direction);
                return result.handled;
            }
            if (item.collapsed()) {
                if (event.key == .enter or (event.key == .char and event.key.char == ' ')) {
                    try item.setCollapsed(false);
                    return true;
                }
            } else if (binding.editor) |editor| {
                const handled = editor.dispatchKey(event);
                // A window command may have closed the entire Multi Diff.
                if (!event.default_prevented) try self.syncInnerScroll(binding, editor.focusedEditor().scrollTop());
                return handled;
            } else if (event.key == .enter) {
                try self.runItemAction(item, .open_binary_diff);
                return true;
            }
        }
        return false;
    }
    pub fn openFile(self: *Self, resource: ?std.Uri) !void {
        if (resource) |uri| {
            if (self.host.open_file) |callback| try callback(self.host.context, uri);
            return;
        }
        const source = self.model orelse return;
        const item = source.activeDiffItem() orelse return;
        try self.runItemAction(item, .open_file);
    }
    fn onHeaderAction(context: *anyopaque, item: *model.DocumentDiffItemViewModel, action: item_template.ItemAction, event: *ui.MouseEvent) !void {
        const self: *Self = @ptrCast(@alignCast(context));
        const binding = self.bindingFor(item) orelse return;
        if (binding.hasHeaderFocus()) try self.focusItemWithHeader(item, true);
        if (action == .toolbar_action) {
            return binding.runToolbarAction(@import("../../../../platform/contextview/browser/contextMenuService.zig").Anchor.mouse(event));
        }
        try self.runItemAction(item, action);
        if (action == .collapse and !item.collapsed()) try self.focusItem(item);
    }

    fn runItemAction(self: *Self, item: *model.DocumentDiffItemViewModel, action: item_template.ItemAction) !void {
        const doc = item.documentDiffItem;
        switch (action) {
            .collapse => try item.setCollapsed(!item.collapsed()),
            .open_file => if (self.host.open_file) |callback| try callback(self.host.context, (doc.modified orelse doc.original.?).uri),
            .open_binary_diff => if (self.host.open_binary_diff) |callback| if (doc.original != null and doc.modified != null) try callback(self.host.context, doc.original.?.uri, doc.modified.?.uri),
            .toolbar_action => return error.MissingToolbarAnchor,
        }
    }
    /// The terminal does not have an enclosing browser mouseleave event
    /// for each embedded editor. Deliver it to mounted children other than
    /// the hit control when the pointer changes native surfaces.
    pub fn leaveEditorHover(self: *Self) void {
        self.leaveEditorHoverExcept(null);
    }

    fn leaveEditorHoverExcept(self: *Self, next: ?*model.DocumentDiffItemViewModel) void {
        if (self.hovered_item == next) return;
        if (self.hovered_item) |previous| if (self.bindingFor(previous)) |binding| {
            if (binding.editor) |editor| editor.leaveEditorHover();
            binding.hovered = false;
            binding.updateToolbarVisibility() catch {};
        };
        self.hovered_item = next;
        if (next) |item| if (self.bindingFor(item)) |binding| {
            binding.hovered = true;
            binding.updateToolbarVisibility() catch {};
        };
    }

    pub fn dispatchMouse(self: *Self, event: *ui.MouseEvent) !bool {
        if (self.scrollbar_drag) {
            if (event.kind == .move) {
                try self.setScrollbarDrag(event.y);
                event.preventDefault();
                return true;
            }
            if (event.kind == .up or event.kind == .click or event.kind == .cancel) {
                self.finishScrollbarDrag();
                event.preventDefault();
                return true;
            }
        }
        if (event.x == self.scroll_view.width and event.y < self.scroll_view.height) {
            const content_height = self.scroll_view.layout.scrollHeight;
            const view_height = self.scroll_view.height;
            if (content_height > view_height and view_height > 0) {
                if (event.kind == .down) {
                    self.scrollbar_drag = true;
                    self.queue.capturePointer(.{ .context = self, .dispatch = capturedScrollbarPointer, .cancel = cancelScrollbarCapture });
                    try self.setScrollbarDrag(event.y);
                    event.preventDefault();
                    return true;
                }
                if (event.kind == .up) {
                    self.finishScrollbarDrag();
                    event.preventDefault();
                    return true;
                }
            }
        }
        if (event.kind == .down) self.finishScrollbarDrag();

        if (event.kind == .wheel) {
            self.leaveEditorHover();
            const pos = self.scroll_view.getScrollPosition();
            try self.setScrollState(@as(isize, @intCast(pos.scrollTop)) + event.delta_y, @as(isize, @intCast(pos.scrollLeft)) + event.delta_x);
            return true;
        }
        const row = self.scroll_view.layout.renderedViewport.start + event.y;
        for (self.manager.items) |managed| if (managed.binding()) |binding| {
            if (binding.hidden) continue;
            const header = binding.headerRange();
            if (header.contains(row)) {
                if (event.kind == .move or event.kind == .down) {
                    self.leaveEditorHoverExcept(binding.item);
                    if (binding.editor) |editor| editor.leaveEditorHover();
                }
                const item = binding.item;
                if (event.kind == .down) try item.setActive();
                if (event.is_trusted and event.current_target != null) return false;
                try binding.dispatchHeaderMouse(event, row - header.start);
                return event.default_prevented;
            }
            const body = binding.bodyRange();
            if (!binding.item.collapsed() and body.contains(row)) {
                if (event.kind == .down) try self.focusItem(binding.item);
                if (binding.editor) |editor| {
                    if (event.kind == .move) self.leaveEditorHoverExcept(binding.item);
                    if (event.is_trusted and event.current_target != null) return false;
                    var local = event.*;
                    local.x -|= self.config.variant.horizontalInsets.left;
                    local.y = row - body.start;
                    const handled = try editor.dispatchMouse(&local);
                    if (local.default_prevented) event.preventDefault();
                    try self.syncInnerScroll(binding, editor.focusedEditor().scrollTop());
                    return handled;
                }
                if (event.kind == .move) self.leaveEditorHover();
                if (event.kind == .down and event.button == .left and binding.binaryActionHit(event.x, row)) {
                    try self.runItemAction(binding.item, .open_binary_diff);
                    return true;
                }
                return false;
            }
        };
        if (event.kind == .move) self.leaveEditorHover();
        return false;
    }

    fn setScrollbarDrag(self: *Self, y: usize) !void {
        const content_height = self.scroll_view.layout.scrollHeight;
        const view_height = self.scroll_view.height;
        if (content_height <= view_height or view_height == 0) return;
        const thumb_height = @max(1, view_height * view_height / content_height);
        const desired = (y +| (thumb_height / 2)) * content_height / view_height;
        try self.setScrollState(@intCast(@min(desired, content_height -| view_height)), @intCast(self.scroll_view.scroll_left));
    }

    fn finishScrollbarDrag(self: *Self) void {
        self.queue.releasePointer(self);
        self.scrollbar_drag = false;
    }

    fn capturedScrollbarPointer(context: *anyopaque, input: dispatch.PointerInput) bool {
        const self: *Self = @ptrCast(@alignCast(context));
        if (!self.scrollbar_drag) return false;
        var event: ui.MouseEvent = .{
            .kind = switch (input.kind) {
                .move => .move,
                .up => .up,
                .click => .click,
                .cancel => .cancel,
                else => return false,
            },
            .x = input.x -| self.origin_x,
            .y = input.y -| self.origin_y,
            .button = input.button,
            .mods = input.mods,
        };
        _ = self.dispatchMouse(&event) catch |err| {
            self.last_error = err;
            self.finishScrollbarDrag();
            return false;
        };
        return true;
    }

    fn cancelScrollbarCapture(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.scrollbar_drag = false;
    }
    pub fn pointerAt(self: *Self, x: usize, y: usize) !ui.Pointer {
        const row = self.scroll_view.layout.renderedViewport.start + y;
        for (self.manager.items) |managed| if (managed.binding()) |binding| {
            if (!binding.hidden and binding.rendered_range.contains(row)) return binding.pointerAt(x, row);
        };
        return .default;
    }
    pub fn cursorCell(self: *Self) ?struct { row: usize, col: usize } {
        if (!self.focused) return null;
        const value = self.model orelse return null;
        const item = value.focusedDiffItem() orelse return null;
        const binding = self.bindingFor(item) orelse return null;
        const editor = binding.editor orelse return null;
        if (item.collapsed() or binding.hidden or binding.hasHeaderFocus()) return null;
        const cell = editor.cursorCell() orelse return null;
        const absolute = binding.bodyRange().start + cell.row;
        if (!binding.rendered_viewport.contains(absolute) or binding.headerRange().contains(absolute)) return null;
        return .{ .row = absolute - binding.rendered_viewport.start, .col = cell.col + self.config.variant.horizontalInsets.left };
    }
    pub fn paint(self: *Self, x: usize, y: usize, width: usize, height: usize) !void {
        self.origin_x = x;
        self.origin_y = y;
        if (width == 0 or height == 0) return;
        if (self.scroll_view.width != width or self.scroll_view.height != height) try self.layout(width, height);
        const bg = if (self.config.theme) |theme| editor_theme.resolveColor(theme, "multiDiffEditor.background", .{ 30, 30, 30 }) else ui.Color{ .r = 30, .g = 30, .b = 30 };
        const fg = if (self.config.theme) |theme| editor_theme.resolveForeground(theme) else ui.Color{ .r = 204, .g = 204, .b = 204 };
        _ = try self.body.layout(x, y, width, height, null);
        const root = try self.background.layout(x, y, width, height, bg);
        const doc = root.ownerDocument();
        const placeholder = root.firstChild() orelse blk: {
            const node = try doc.createElement(.div);
            _ = try root.appendChild(node);
            break :blk node;
        };
        const scrollbar = placeholder.nextSibling() orelse blk: {
            const node = try doc.createElement(.div);
            _ = try root.appendChild(node);
            break :blk node;
        };
        if (self.manager.items.len == 0) {
            const message = if (self.model == null or self.model.?.isLoading()) "Loading..." else "No Changed Files";
            try placeholder.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt((width -| message.len) / 2) },
                .top = .{ .cells = @floatFromInt(height / 2) },
                .width = .{ .cells = @floatFromInt(message.len) },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .color = fg,
            });
            if (placeholder.firstChild()) |text| {
                try text.setTextContent(message);
            } else {
                _ = try placeholder.appendChild(try doc.createText(message));
            }
            scrollbar.setStyle(.{ .display = .none }) catch {};
        } else {
            placeholder.setStyle(.{ .display = .none }) catch {};
            try self.paintScrollbarDom(scrollbar, self.scroll_view.width, height);
        }
        if (self.manager.items.len == 0) return;
        for (self.manager.items) |managed| if (managed.binding()) |binding| try binding.paint(x, y);
    }

    fn paintScrollbarDom(self: *Self, node: *ui.Node, x: usize, height: usize) !void {
        if (self.scroll_view.width + 1 > self.config.width or height == 0) {
            node.setStyle(.{ .display = .none }) catch {};
            return;
        }
        const content_height = self.scroll_view.layout.scrollHeight;
        const view_height = self.scroll_view.height;
        if (content_height <= view_height or view_height == 0) {
            node.setStyle(.{ .display = .none }) catch {};
            return;
        }
        const thumb_height = @max(1, view_height * view_height / content_height);
        const max_top = content_height - view_height;
        const thumb_top = @min(view_height -| thumb_height, self.scroll_view.layout.scrollTop * (view_height -| thumb_height) / @max(max_top, 1));
        const theme_color = editor_theme.resolveColor(self.config.theme, "scrollbarSlider.background", .{ 108, 108, 108 });
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(thumb_top) },
            .width = .{ .cells = 1 },
            .height = .{ .cells = @floatFromInt(thumb_height) },
            .background = theme_color,
        });
    }
};
