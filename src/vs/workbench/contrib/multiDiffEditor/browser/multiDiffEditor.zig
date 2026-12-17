// Port of `src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.ts`.
// This pane owns the multi-diff widget and retains its editor input. Session
// state is keyed by source URI/group using the shared editor memento.
const std = @import("std");
const editor_view = @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig");
const View = editor_view.IEditorView;
const ui = @import("ui");
const input_mod = @import("multiDiffEditorInput.zig");
const widget_mod = @import("../../../../editor/browser/widget/multiDiffEditor/multiDiffEditorWidget.zig");
const vm_mod = @import("../../../../editor/browser/widget/multiDiffEditor/multiDiffEditorViewModel.zig");
const scroll_mod = @import("../../../../editor/browser/widget/multiDiffEditor/compressedVirtualizedScrollView.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const Selection = @import("../../../../editor/common/core/selection.zig").Selection;
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const common = @import("../common/multiDiffEditor.zig");
const event = @import("../../../../base/common/event.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const storage = @import("../../../../platform/storage/common/storage.zig");
const Workspace = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const editor_common = @import("../../../common/editor.zig");
const diff_common = @import("../../../../editor/common/multiDiffEditor.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const FileIconThemeData = @import("../../../services/themes/browser/fileIconThemeData.zig").FileIconThemeData;
const ListService = @import("../../../../platform/list/browser/listService.zig").ListService;
const runOnChangeModule = @import("../../../../base/common/observableInternal/utils/runOnChange.zig");

pub const ID = common.MULTI_DIFF_EDITOR_ID;
const contextkeys = @import("../../../../platform/contextkey/common/contextkey.zig");
const IEditorService = @import("../../../services/editor/common/editorService.zig").IEditorService;

/// Project the active pane's context into the terminal command scope. The
/// pane emits changed for layout, active control, preferences and list focus.
/// Inactive panes retain their own context for their title menus.
pub const MultiDiffContext = struct {
    editor_listener: ?event.SignalSubscription = null,
    editors: IEditorService = undefined,
    bindings: Bindings = undefined,

    const Bindings = struct {
        all_collapsed: contextkeys.IContextKey,
        render_side_by_side: contextkeys.IContextKey,
        file_list_available: contextkeys.IContextKey,
        file_list_enabled: contextkeys.IContextKey,
        file_list_visible: contextkeys.IContextKey,
        file_list_focus: contextkeys.IContextKey,
        file_list_view_mode: contextkeys.IContextKey,
        file_list_position: contextkeys.IContextKey,
    };

    pub fn bind(self: *@This(), keys: contextkeys.IContextKeyService, editors: IEditorService) !void {
        self.editors = editors;
        self.bindings = .{
            .all_collapsed = try keys.createKey("multiDiffEditorAllCollapsed", .{ .boolean = false }),
            .render_side_by_side = try keys.createKey("multiDiffEditorRenderSideBySide", .{ .boolean = true }),
            .file_list_available = try keys.createKey("multiDiffEditorFileListAvailable", .{ .boolean = false }),
            .file_list_enabled = try keys.createKey("multiDiffEditorFileListEnabled", .{ .boolean = false }),
            .file_list_visible = try keys.createKey("multiDiffEditorFileListVisible", .{ .boolean = false }),
            .file_list_focus = try keys.createKey("multiDiffEditorFileListFocus", .{ .boolean = false }),
            .file_list_view_mode = try keys.createKey("multiDiffEditorFileListViewMode", .{ .string = "list" }),
            .file_list_position = try keys.createKey("multiDiffEditorFileListPosition", .{ .string = "right" }),
        };
        self.editor_listener = try editors.on_did_active_editor_change.listenSignal(self, update);
    }

    pub fn dispose(self: *@This()) void {
        if (self.editor_listener) |listener| listener.dispose();
        self.editor_listener = null;
    }

    fn active(self: *@This()) ?*MultiDiffEditor {
        const pane = self.editors.activeEditorPane() orelse return null;
        return fromTab(pane_mod.Tab.fromInterface(pane) orelse return null);
    }

    pub fn observe(self: *@This(), pane: *MultiDiffEditor) !void {
        if (self.editor_listener == null) return;
        pane.context_keys = self;
        // Owned by this pane's emitter, which dies before the opening service.
        _ = try pane.changed.listen(pane, onChanged);
    }

    fn onChanged(_: void, pane: *MultiDiffEditor) !void {
        const self = pane.context_keys orelse return;
        if (self.editor_listener != null and self.active() == pane) self.publish(pane);
    }

    fn update(self: *@This()) !void {
        if (self.active()) |pane| return self.publish(pane);
        inline for (@typeInfo(Bindings).@"struct".field_names) |name| @field(self.bindings, name).reset();
    }

    fn publish(self: *@This(), pane: *MultiDiffEditor) void {
        const keys = self.bindings;
        keys.all_collapsed.set(.{ .boolean = pane.widget.impl.allCollapsed() });
        keys.render_side_by_side.set(.{ .boolean = pane.widget.impl.config.render_side_by_side orelse true });
        keys.file_list_available.set(.{ .boolean = pane.fileListAvailable() });
        keys.file_list_enabled.set(.{ .boolean = pane.fileListEnabled() });
        keys.file_list_visible.set(.{ .boolean = pane.fileListVisible() });
        keys.file_list_focus.set(.{ .boolean = pane.fileListFocused() });
        keys.file_list_view_mode.set(.{ .string = @tagName(pane.fileListViewMode()) });
        keys.file_list_position.set(.{ .string = @tagName(pane.fileListPosition()) });
    }
};

pub const MultiDiffEditor = struct {
    const Self = @This();
    pub const Widget = widget_mod.MultiDiffEditorWidget;
    pub const Host = Widget.Host;
    pub const Composite = @import("multiDiffEditorWithFileListWidget.zig").MultiDiffEditorWithFileListWidget;
    pub const Settings = struct {
        configuration_service: configuration.IConfigurationService,
        storage_service: storage.IStorageService,
        workspace: ?*Workspace = null,
        lists: ?*ListService = null,
        file_icons: *const FileIconThemeData = &.{},
    };
    allocator: std.mem.Allocator,
    input: *input_mod.MultiDiffEditorInput,
    widget: *Widget,
    input_container: ?*ui.Node = null,
    composite: ?*Composite = null,
    preferences: ?*common.Preferences = null,
    preferences_listener: ?*runOnChangeModule.RunOnChange(common.Preferences.State, void) = null,
    widget_listener: ?event.SignalSubscription = null,
    active_control_listener: ?event.SignalSubscription = null,
    composite_listener: ?event.SignalSubscription = null,
    resolving_listener: ?*runOnChangeModule.RunOnChange(bool, void) = null,
    pending_reveal: ?PendingReveal = null,
    changed: event.Emitter(void),
    context_keys: ?*MultiDiffContext = null,

    const PendingReveal = struct {
        arena: std.heap.ArenaAllocator,
        data: diff_common.IMultiDiffEditorRevealData,
        fn deinit(self: *PendingReveal) void {
            self.arena.deinit();
        }
    };

    pub fn create(allocator: std.mem.Allocator, io: std.Io, input: *input_mod.MultiDiffEditorInput, window: *dispatch.Queue, host: Host, worker: ?vm_mod.WorkerServices, width: usize, height: usize, preserve_focus: bool, settings: ?Settings) !*Self {
        const preferences = if (settings) |services| try common.Preferences.create(allocator, services.configuration_service, services.storage_service) else null;
        var transferred = false;
        errdefer if (!transferred) if (preferences) |prefs| prefs.dispose();
        if (preferences) |prefs| if (prefs.available) try input.setResourceOrder(prefs.state().view_mode);
        const variant = if (preferences) |prefs| prefs.state().variant else common.defaultMultiDiffEditorExperimentalVariant;
        const composite = if (preferences != null and preferences.?.available) try Composite.create(allocator, io, window, host, variant, settings.?.storage_service, settings.?.workspace, settings.?.lists, settings.?.file_icons, preferences.?.state().enabled, preferences.?.state().view_mode, preferences.?.state().position) else null;
        const widget = if (composite) |value| value.widget else try Widget.create(allocator, io, window, host, variant);
        errdefer if (!transferred) {
            if (composite) |value| value.destroy() else widget.destroy();
        };
        const self = try allocator.create(Self);
        self.* = .{ .allocator = allocator, .input = input.retain(), .widget = widget, .composite = composite, .preferences = preferences, .changed = event.Emitter(void).init(allocator) };
        transferred = true;
        errdefer self.destroy();
        if (composite) |value| try value.layoutWidget(width, height) else try widget.layout(width, height);
        const vm = try input.getViewModel(io, window, worker);
        if (composite) |value| try value.setViewModel(vm, preserve_focus) else try widget.setViewModel(vm, .{ .preserveFocus = preserve_focus });
        self.widget_listener = try widget.on_did_change_layout.listenDisposable(self, onChanged);
        self.active_control_listener = try widget.on_did_change_active_control.listenDisposable(self, onChanged);
        self.resolving_listener = try runOnChangeModule.runOnChange(bool, void, self.allocator, input.resolvingDocumentsObservable(), self, onResolvingChanged);
        if (composite) |value| self.composite_listener = try value.changed.listenDisposable(self, onChanged);
        if (preferences) |prefs| self.preferences_listener = try runOnChangeModule.runOnChange(common.Preferences.State, void, self.allocator, prefs.stateObservable(), self, onPreferencesChanged);
        try host.parent.addEventListener(self.pointerListener());
        self.input_container = host.parent.retain();
        return self;
    }

    fn pointerListener(self: *Self) ui.Listener {
        return .{ .context = self, .capture = true, .mouse_down = onMouse, .mouse_move = onMouse, .mouse_up = onMouse, .click = onMouse, .dblclick = onMouse, .wheel = onMouse, .mouse_leave = onLeave };
    }

    fn onLeave(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        if (event.target == self.input_container) self.widget.impl.leaveEditorHover();
    }

    // The composite handles scrolling, the file list and activation before
    // the target sees the event. Inner editor and header listeners own input.
    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        if (!event.is_trusted or event.default_prevented) return;
        const container = event.current_target orelse return;
        const bounds = container.boundingRect();
        var local = event.*;
        local.x -|= bounds.x.snap();
        local.y -|= bounds.y.snap();
        if (event.kind == .move) if (container.ownerDocument().defaultView()) |window| {
            window.pointer = self.pointerAt(local.x, local.y) catch .default;
        };
        if (self.dispatchMouse(&local) catch |err| {
            std.log.warn("Multi Diff mouse input failed: {s}", .{@errorName(err)});
            return;
        }) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn onResolvingChanged(self: *Self, _: bool, _: bool, _: []const void) !void {
        try onChanged({}, self);
    }

    fn onChanged(_: void, self: *Self) !void {
        self.applyPendingReveal() catch |err| {
            if (err != error.DiffResourceNotFound) return err;
        };
        try self.changed.fire({});
    }
    fn cloneUri(a: std.mem.Allocator, value: ?std.Uri) !?std.Uri {
        return if (value) |uri| try std.Uri.parse(try std_uri.encodedResource(a, uri)) else null;
    }
    pub fn setOptions(self: *Self, options: editor_common.IMultiDiffEditorOptions) !void {
        self.widget.impl.preserve_focus_on_load = options.preserveFocus;
        const state = options.viewState orelse return;
        const reveal = state.revealData orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        var transferred = false;
        errdefer if (!transferred) arena.deinit();
        const a = arena.allocator();
        const pending: PendingReveal = .{
            .data = .{
                .resource = .{ .original = try cloneUri(a, reveal.resource.original), .modified = try cloneUri(a, reveal.resource.modified) },
                .range = reveal.range,
            },
            .arena = arena,
        };
        if (self.pending_reveal) |*previous| previous.deinit();
        self.pending_reveal = pending;
        transferred = true;
        try self.applyPendingReveal();
    }
    fn applyPendingReveal(self: *Self) !void {
        var pending = self.pending_reveal orelse return;
        self.pending_reveal = null;
        self.widget.reveal(pending.data.resource, pending.data.range) catch |err| {
            if (err == error.DiffResourceNotFound) {
                const loading = if (self.widget.getViewModel()) |vm| vm.isLoading() or !std.mem.eql(*vm_mod.DocumentDiffItemViewModel, vm.pending, vm.items()) else true;
                if (loading or self.input.isResolvingDocuments()) {
                    self.pending_reveal = pending;
                    return;
                }
            }
            pending.deinit();
            return err;
        };
        pending.deinit();
    }
    fn onPreferencesChanged(self: *Self, state: common.Preferences.State, _: common.Preferences.State, _: []const void) !void {
        try onPreferences(state, self);
    }

    fn onPreferences(state: common.Preferences.State, self: *Self) !void {
        if (self.widget.impl.variant != state.variant) try self.widget.setVariant(state.variant);
        if (self.composite) |value| {
            try self.input.setResourceOrder(state.view_mode);
            try value.setPreferences(state.enabled, state.view_mode, state.position);
        }
        try self.changed.fire({});
    }
    pub fn detachServices(self: *Self) void {
        if (self.preferences_listener) |listener| listener.destroy();
        if (self.widget_listener) |listener| listener.dispose();
        if (self.active_control_listener) |listener| listener.dispose();
        self.active_control_listener = null;
        if (self.composite_listener) |listener| listener.dispose();
        if (self.resolving_listener) |listener| listener.destroy();
        self.resolving_listener = null;
        if (self.pending_reveal) |*pending| pending.deinit();
        self.pending_reveal = null;
        self.preferences_listener = null;
        self.widget_listener = null;
        self.composite_listener = null;
        if (self.composite) |value| value.detachFileList();
        if (self.preferences) |prefs| prefs.dispose();
        self.preferences = null;
    }
    pub fn destroy(self: *Self) void {
        if (self.input_container) |container| {
            _ = container.removeEventListener(self.pointerListener());
            container.release();
            self.input_container = null;
        }
        self.detachServices();
        if (self.composite) |value| value.destroy() else self.widget.destroy();
        self.input.destroy();
        self.changed.deinit();
        self.allocator.destroy(self);
    }
    pub fn layout(self: *Self, width: usize, height: usize) void {
        if (self.composite) |value| value.layoutWidget(width, height) catch {} else self.widget.layout(width, height) catch {};
    }
    pub fn setWorkspace(self: *Self, workspace: ?*Workspace) !void {
        if (self.composite) |value| try value.setWorkspace(workspace);
    }
    pub fn setThemeColors(self: *Self, palette: ?*const ThemeColors) void {
        if (self.composite) |value| value.setThemeColors(palette) else self.widget.impl.setThemeColors(if (palette) |value| value.interface() else null) catch {};
    }
    pub fn paint(self: *Self, x: usize, y: usize, width: usize, height: usize) !void {
        if (self.composite) |value| try value.paint(x, y, width, height) else try self.widget.paint(x, y, width, height);
    }
    pub fn focus(self: *Self) !void {
        if (self.composite) |value| {
            try value.setFocused(true);
            try value.focusDiff();
        } else try self.widget.setFocused(true);
    }
    pub fn setFocused(self: *Self, focused: bool) !void {
        if (self.composite) |value| try value.setFocused(focused) else try self.widget.setFocused(focused);
    }
    pub fn focusFileList(self: *Self) !void {
        const value = self.composite orelse return;
        if (self.preferences) |prefs| {
            if (common.isFileListHidden(prefs.storage_service)) try common.toggleMultiDiffEditorFileList(prefs.storage_service);
        }
        try value.focusFileList();
    }
    pub fn fileListAvailable(self: *const Self) bool {
        return self.composite != null;
    }
    pub fn fileListEnabled(self: *const Self) bool {
        return if (self.composite) |value| value.enabled else false;
    }
    pub fn fileListVisible(self: *const Self) bool {
        return if (self.composite) |value| value.isFileListVisible() else false;
    }
    pub fn fileListFocused(self: *const Self) bool {
        return if (self.composite) |value| value.isFileListFocused() else false;
    }
    pub fn fileListViewMode(self: *const Self) common.MultiDiffEditorFileListViewMode {
        return if (self.composite) |value| value.mode else .list;
    }
    pub fn fileListPosition(self: *const Self) common.MultiDiffEditorFileListPosition {
        return if (self.composite) |value| value.position else .right;
    }
    pub fn focusTabEdge(self: *Self, direction: ui.dom.FocusDirection) !bool {
        return if (self.composite) |value| value.focusTabEdge(direction) else self.widget.focusTabEdge(direction);
    }
    pub fn dispatchTabFocus(self: *Self, input: *ui.KeyEvent, direction: ui.dom.FocusDirection) !bool {
        return if (self.composite) |value| value.dispatchTabFocus(input, direction) else self.widget.dispatchTabFocus(input, direction);
    }
    pub fn dispatchKey(self: *Self, input: *ui.KeyEvent) !bool {
        return if (self.composite) |value| value.dispatchKey(input) else self.widget.dispatchKey(input);
    }
    pub fn dispatchMouse(self: *Self, input: *ui.MouseEvent) !bool {
        return if (self.composite) |value| value.dispatchMouse(input) else self.widget.dispatchMouse(input);
    }
    pub fn pointerAt(self: *Self, x: usize, y: usize) !ui.Pointer {
        return if (self.composite) |value| value.pointerAt(x, y) else self.widget.pointerAt(x, y);
    }
    pub fn viewStateResource(self: *const Self, allocator: std.mem.Allocator) ![]u8 {
        return allocator.dupe(u8, self.input.source_uri);
    }
    const WireState = struct {
        scrollState: scroll_mod.ScrollPosition,
        docStates: []widget_mod.IMultiDiffDocState,
        activeDiffItemKey: ?[]u8 = null,
    };
    pub fn computeEditorViewState(self: *Self, allocator: std.mem.Allocator) ![]u8 {
        var state = try self.widget.getViewState(allocator);
        defer state.deinit();
        return std.json.Stringify.valueAlloc(allocator, WireState{ .scrollState = state.scrollState, .docStates = state.docStates, .activeDiffItemKey = state.activeDiffItemKey }, .{});
    }
    pub fn restoreEditorViewState(self: *Self, encoded: []const u8) !void {
        const parsed = try std.json.parseFromSlice(WireState, self.allocator, encoded, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try self.widget.setViewState(.{ .allocator = self.allocator, .scrollState = parsed.value.scrollState, .docStates = parsed.value.docStates, .activeDiffItemKey = parsed.value.activeDiffItemKey });
    }
};

const pane_mod = @import("../../../browser/parts/editor/editorPane.zig");
pub fn fromTab(tab: *pane_mod.Tab) ?*MultiDiffEditor {
    return get((tab.multi_diff orelse return null).context);
}

fn get(context: *anyopaque) *MultiDiffEditor {
    return @ptrCast(@alignCast(context));
}

pub fn control(pane: *MultiDiffEditor) pane_mod.MultiDiffControl {
    return .{ .context = pane, .widget = pane.widget, .resources_changed = &pane.input.on_did_change_resources, .documents_changed = &pane.input.document_set.on_did_change_documents, .source_uri = pane.input.source_uri, .title = titleView(pane), .file_list = .{
        .context = pane,
        .focus_file_list = struct {
            fn focus(context: *anyopaque) !void {
                const owner: *MultiDiffEditor = @ptrCast(@alignCast(context));
                try owner.focusFileList();
            }
        }.focus,
        .restore_focus_file_list = struct {
            fn focus(context: *anyopaque) void {
                const owner: *MultiDiffEditor = @ptrCast(@alignCast(context));
                owner.focusFileList() catch {};
            }
        }.focus,
    }, .vtable = &control_vtable };
}
const control_vtable: pane_mod.MultiDiffControl.VTable = .{
    .count = count,
    .entry = entryAt,
    .detach = detach,
    .paint = paintControl,
    .layout = layoutControl,
    .set_theme_colors = setThemeColorsControl,
    .focus = focusControl,
    .set_focused = setFocusedControl,
    .focus_tab_edge = focusTabEdgeControl,
    .dispatch_tab_focus = dispatchTabFocusControl,
    .dispatch_key = dispatchKeyControl,
    .compute_editor_view_state = computeEditorViewStateControl,
    .restore_editor_view_state = restoreEditorViewStateControl,
    .destroy = destroyControl,
};

fn count(context: *anyopaque) usize {
    return get(context).input.entries.len;
}
fn entryAt(context: *anyopaque, index: usize) pane_mod.MultiDiffControl.Entry {
    const entry = get(context).input.entries[index];
    return .{ .item = entry.item, .original = entry.original, .modified = entry.modified };
}
fn detach(context: *anyopaque) void {
    const pane = get(context);
    pane.input.detachSource();
    pane.detachServices();
    pane.widget.setViewModel(null, .{}) catch {};
}
fn paintControl(context: *anyopaque, x: usize, y: usize, width: usize, height: usize) anyerror!void {
    return get(context).paint(x, y, width, height);
}
fn layoutControl(context: *anyopaque, width: usize, height: usize) void {
    return get(context).layout(width, height);
}
fn setThemeColorsControl(context: *anyopaque, palette: ?*const ThemeColors) void {
    return get(context).setThemeColors(palette);
}
fn focusControl(context: *anyopaque) anyerror!void {
    return get(context).focus();
}
fn setFocusedControl(context: *anyopaque, focused: bool) anyerror!void {
    return get(context).setFocused(focused);
}
fn focusTabEdgeControl(context: *anyopaque, direction: ui.dom.FocusDirection) anyerror!bool {
    return get(context).focusTabEdge(direction);
}
fn dispatchTabFocusControl(context: *anyopaque, input: *ui.KeyEvent, direction: ui.dom.FocusDirection) anyerror!bool {
    return get(context).dispatchTabFocus(input, direction);
}
fn dispatchKeyControl(context: *anyopaque, input: *ui.KeyEvent) anyerror!bool {
    return get(context).dispatchKey(input);
}
fn computeEditorViewStateControl(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
    return get(context).computeEditorViewState(allocator);
}
fn restoreEditorViewStateControl(context: *anyopaque, encoded: []const u8) anyerror!void {
    return get(context).restoreEditorViewState(encoded);
}
fn destroyControl(context: *anyopaque) void {
    return get(context).destroy();
}

fn titleView(pane: *MultiDiffEditor) @import("../../../browser/parts/editor/editorTitleControl.zig").MultiDiffView {
    return .{
        .context = pane,
        .changed = &pane.changed,
        .pane_id = ID,
        .active_control = multiDiffActiveControl,
        .get_context_key = multiDiffGetContextKey,
        .all_collapsed = multiDiffAllCollapsed,
        .render_side_by_side = multiDiffRenderSideBySide,
        .file_list_available = multiDiffFileListAvailable,
        .file_list_enabled = multiDiffFileListEnabled,
        .file_list_visible = multiDiffFileListVisible,
        .file_list_focused = multiDiffFileListFocused,
        .file_list_view_mode = multiDiffFileListViewMode,
        .file_list_position = multiDiffFileListPosition,
    };
}

fn multiDiffActiveControl(context: *anyopaque) ?*pane_mod.DiffWidget {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.widget.activeControl();
}

fn multiDiffGetContextKey(context: *anyopaque, key: []const u8) ?@import("../../../../platform/contextkey/common/contextkey.zig").ContextKeyValue {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.widget.impl.getContextKey(key);
}

fn multiDiffAllCollapsed(context: *anyopaque) bool {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.widget.impl.allCollapsed();
}

fn multiDiffRenderSideBySide(context: *anyopaque) ?bool {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.widget.impl.config.render_side_by_side;
}

fn multiDiffFileListAvailable(context: *anyopaque) bool {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.fileListAvailable();
}

fn multiDiffFileListEnabled(context: *anyopaque) bool {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.fileListEnabled();
}

fn multiDiffFileListVisible(context: *anyopaque) bool {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.fileListVisible();
}

fn multiDiffFileListFocused(context: *anyopaque) bool {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return pane.fileListFocused();
}

fn multiDiffFileListViewMode(context: *anyopaque) []const u8 {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return @tagName(pane.fileListViewMode());
}

fn multiDiffFileListPosition(context: *anyopaque) []const u8 {
    const pane: *MultiDiffEditor = @ptrCast(@alignCast(context));
    return @tagName(pane.fileListPosition());
}
