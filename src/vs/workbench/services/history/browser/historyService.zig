// Port of the file history and navigation stack portions of
// `src/vs/workbench/services/history/browser/historyService.ts`.
// Terminal editor inputs identify local resources by their native paths.
// Excludes are resolved once for the whole configuration instead of per
// workspace root, and deleted paths are pruned from the file watcher events.
// The recent-list change emitter notifies Quick Access after pruning so an
// already open picker drops the deleted row.
const std = @import("std");
const Allocator = std.mem.Allocator;
const editor_common = @import("../../../common/editor.zig");
const storage_mod = @import("../../../../platform/storage/common/storage.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const glob = @import("../../../../base/common/glob.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const files = @import("../../../../platform/files/common/files.zig");
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const GoFilter = @import("../common/history.zig").GoFilter;
const GoScope = @import("../common/history.zig").GoScope;

fn matchesLocalResource(scheme_filter: ?[]const u8, authority_filter: ?[]const u8) bool {
    if (scheme_filter) |scheme| {
        if (!std.mem.eql(u8, scheme, "file")) return false;
    }
    if (authority_filter) |authority| {
        if (authority.len != 0) return false;
    }
    return true;
}

fn freeExcludeEntries(allocator: Allocator, entries: []glob.ExcludeEntry) void {
    for (entries) |entry| {
        allocator.free(entry.pattern);
        if (entry.when) |when| allocator.free(when);
    }
    allocator.free(entries);
}

pub const EditorNavigationStackEntry = struct {
    group_id: editor_common.GroupIdentifier,
    path: []u8,
    selection: ?editor_common.IEditorPaneSelection = null,
    top_view_line: usize = 1,

    fn deinit(self: *EditorNavigationStackEntry, allocator: Allocator) void {
        allocator.free(self.path);
        if (self.selection) |selection| selection.dispose();
        allocator.destroy(self);
    }
};

pub const EditorNavigationStack = struct {
    allocator: Allocator,
    entries: std.ArrayList(*EditorNavigationStackEntry),
    // Number of entries through the current entry, including it.
    cursor: usize = 0,
    previous_cursor: ?usize = null,
    max: usize = 50,

    pub fn init(allocator: Allocator) EditorNavigationStack {
        return .{ .allocator = allocator, .entries = .empty };
    }

    pub fn deinit(self: *EditorNavigationStack) void {
        self.entries.deinit(self.allocator);
    }

    pub fn clear(self: *EditorNavigationStack) void {
        self.entries.clearRetainingCapacity();
        self.cursor = 0;
        self.previous_cursor = null;
    }

    pub fn canGoBack(self: *const EditorNavigationStack) bool {
        return self.cursor > 1;
    }

    pub fn canGoForward(self: *const EditorNavigationStack) bool {
        return self.cursor > 0 and self.cursor < self.entries.items.len;
    }

    pub fn goBack(self: *EditorNavigationStack) ?*EditorNavigationStackEntry {
        if (!self.canGoBack()) return null;
        return self.setCursor(self.cursor - 1);
    }

    pub fn goForward(self: *EditorNavigationStack) ?*EditorNavigationStackEntry {
        if (!self.canGoForward()) return null;
        return self.setCursor(self.cursor + 1);
    }

    fn setCursor(self: *EditorNavigationStack, cursor: usize) ?*EditorNavigationStackEntry {
        self.previous_cursor = if (self.cursor > 0) self.cursor else null;
        self.cursor = cursor;
        return self.current();
    }

    pub fn goPrevious(self: *EditorNavigationStack) ?*EditorNavigationStackEntry {
        if (self.previous_cursor) |previous| return self.setCursor(previous);
        return self.goBack();
    }

    pub fn goLast(self: *EditorNavigationStack) ?*EditorNavigationStackEntry {
        if (self.entries.items.len == 0) return null;
        return self.setCursor(self.entries.items.len);
    }

    pub fn current(self: *const EditorNavigationStack) ?*EditorNavigationStackEntry {
        if (self.cursor == 0) return null;
        return self.entries.items[self.cursor - 1];
    }

    fn sameEntry(a: *const EditorNavigationStackEntry, path: []const u8, group_id: editor_common.GroupIdentifier, selection: ?editor_common.IEditorPaneSelection) bool {
        if (a.group_id != group_id or !std.mem.eql(u8, a.path, path)) return false;
        if (a.selection == null and selection == null) return true;
        if (a.selection == null or selection == null) return false;
        return a.selection.?.compare(&selection.?) == .IDENTICAL;
    }

    pub fn record(self: *EditorNavigationStack, entry: *EditorNavigationStackEntry) void {
        if (self.current()) |current_entry| {
            if (sameEntry(current_entry, entry.path, entry.group_id, entry.selection)) {
                current_entry.top_view_line = entry.top_view_line;
                // Entries are shared among filtered stacks. Do not transfer
                // selection ownership from the new entry while deduplicating
                // one stack; another stack may still need that entry.
                return;
            }
        }
        self.entries.shrinkRetainingCapacity(self.cursor);
        self.previous_cursor = null;
        if (self.entries.items.len >= self.max) {
            _ = self.entries.orderedRemove(0);
            self.cursor -|= 1;
        }
        self.entries.append(self.allocator, entry) catch return;
        self.cursor = self.entries.items.len;
    }

    pub fn removePath(self: *EditorNavigationStack, path: []const u8) void {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (std.mem.eql(u8, self.entries.items[index].path, path)) {
                _ = self.entries.orderedRemove(index);
                if (index < self.cursor) self.cursor -= 1;
                self.previous_cursor = null;
            } else index += 1;
        }
    }
};

pub const ClosedEditor = struct {
    path: []u8,
    group_id: editor_common.GroupIdentifier,
    index: usize,
    sticky: bool,
    pinned: bool,
    batch_id: u64,
};

const navigation = @import("../../editor/common/editorService.zig");
const NavigationPane = navigation.NavigationPane;
const layout_service = @import("../../layout/browser/layoutService.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const text_files = @import("../../textfile/common/textFileService.zig");

const recent = @import("../../../../platform/workspaces/common/workspaces.zig");
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");
const dependency = @import("../../../../platform/instantiation/common/descriptors.zig").dependency;
const contracts = @import("../common/history.zig");

/// The terminal editor and Quick Access share stable window-owned storage.
/// Resolve the service dependencies and start observing editor changes before
/// either fresh or serialized groups cross their restoration barrier.
pub const Registration = struct {
    service: *HistoryService,
    navigation: navigation.IEditorNavigationHost,
    cwd: []const u8,
    io: std.Io,
    api: contracts.IHistoryService = undefined,

    const id = instantiation.ServiceIdentifier(Registration, "historyRegistration");

    pub fn register(self: *Registration, services: *@import("../../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection) !void {
        _ = try services.set(id, self);
        _ = try services.setDescriptor(contracts.history_service_id, comptime .{
            .create = create,
            .dispose = release,
            .dependencies = &.{
                dependency(id),
                dependency(navigation.editor_service_id),
                dependency(layout_service.layout_service_id),
                dependency(keys.context_key_service_id),
                dependency(files.file_service_id),
                dependency(recent.workspaces_service_id),
                dependency(storage_mod.storage_service_id),
            },
        });
    }

    fn create(_: Allocator, accessor: instantiation.ServicesAccessor) !*contracts.IHistoryService {
        const self = try accessor.get(id);
        const service = self.service;
        if (service.editor_host != null) return &self.api;
        const storage = try accessor.get(storage_mod.storage_service_id);
        const workspaces = try accessor.get(recent.workspaces_service_id);
        try service.registerListeners(.{
            .editors = try accessor.get(navigation.editor_service_id),
            .layout = try accessor.get(layout_service.layout_service_id),
            .navigation = self.navigation,
            .cwd = self.cwd,
            .io = self.io,
            .context_keys = (try accessor.get(keys.context_key_service_id)).*,
            .file_service = (try accessor.get(files.file_service_id)).*,
        });
        errdefer service.disposeEditorListeners();
        try service.setStorageService(storage.*);
        service.workspaces = workspaces.*;
        self.api = service.interface();
        return &self.api;
    }

    // The window releases the backing service before editor and storage teardown.
    fn release(_: Allocator, _: *contracts.IHistoryService) void {}
};

pub const HistoryService = struct {
    /// Upstream `HISTORY_STORAGE_KEY`: the recently opened editors, stored in
    /// workspace-scoped storage.
    pub const history_storage_key = "history.entries";
    /// Upstream `MAX_HISTORY_ITEMS`.
    pub const max_history_items: usize = 200;

    allocator: Allocator,
    paths: std.ArrayList([]u8),
    max: usize = max_history_items,
    /// Fired when file changes or exclusion updates remove entries from the
    /// recently opened list. Quick Access refreshes an open file picker so a
    /// deletion reported after the picker was shown does not leave a stale row.
    on_did_change_recent: Emitter(void),
    storage: ?storage_mod.IStorageService = null,
    save_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    workspaces: ?recent.IWorkspacesService = null,
    workspace: ?*WorkspaceContextService = null,
    /// Upstream `workbench.editor.navigationScope`.
    navigation_scope: GoScope = .DEFAULT,
    configuration_service: ?configuration.IConfigurationService = null,
    configuration_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    exclude_provider: ?ExcludeProvider = null,
    exclude_matcher: ?glob.ParsedExcludeExpression = null,
    history_loaded: bool = false,
    /// All navigation entries are owned by this pool and shared by the
    /// default, group and editor scoped stacks.
    entries: std.ArrayList(*EditorNavigationStackEntry),
    default_stacks: EditorNavigationStacks,
    group_stacks: std.AutoHashMap(editor_common.GroupIdentifier, *EditorNavigationStacks),
    editor_stacks: std.StringHashMap(*EditorNavigationStacks),
    closed_editors: std.ArrayList(ClosedEditor),
    closed_batch_id: u64 = 0,

    editor_host: ?EditorHost = null,
    file_changes: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    active_listener: ?usize = null,
    close_listener: ?usize = null,
    visible_listener: ?usize = null,
    history_pane: ?NavigationPane = null,
    pane_disposal: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    history_navigating: bool = false,
    can_navigate_back: ?keys.IContextKey = null,
    can_navigate_forward: ?keys.IContextKey = null,
    in_closed_batch: bool = false,

    pub const EditorHost = struct {
        editors: *const navigation.IEditorService,
        layout: *const layout_service.IWorkbenchLayoutService,
        navigation: navigation.IEditorNavigationHost,
        file_service: files.IFileService,
        cwd: []const u8,
        io: std.Io,
        context_keys: ?keys.IContextKeyService = null,
    };

    /// The editor service publishes both active model and mounted pane events;
    /// the latter guarantees that the pane exists before subscribing to its
    /// selection and working-copy change emitters.
    pub fn registerListeners(self: *HistoryService, host: EditorHost) !void {
        self.editor_host = host;
        errdefer self.disposeEditorListeners();
        if (host.context_keys) |context| {
            self.can_navigate_back = try context.createKey("canNavigateBack", .{ .boolean = false });
            self.can_navigate_forward = try context.createKey("canNavigateForward", .{ .boolean = false });
        }
        self.file_changes = try host.file_service.on_did_files_change.listenDisposable(self, onDidFilesChange);
        self.active_listener = try host.navigation.active_changed.listen(self, onActiveHistoryEditor);
        self.visible_listener = try host.navigation.visible_changed.listen(self, onHistoryVisibleEditorsChanged);
        self.close_listener = try host.navigation.closed.listen(self, onDidCloseEditor);
        try onHistoryVisibleEditorsChanged({}, self);
    }

    fn disposeEditorListeners(self: *HistoryService) void {
        const host = self.editor_host orelse return;
        if (self.file_changes) |listener| listener.dispose();
        self.file_changes = null;
        if (self.active_listener) |id| host.navigation.active_changed.unlisten(id);
        if (self.visible_listener) |id| host.navigation.visible_changed.unlisten(id);
        if (self.close_listener) |id| host.navigation.closed.unlisten(id);
        self.detachHistoryTab();
        self.active_listener = null;
        self.visible_listener = null;
        self.close_listener = null;
        if (self.can_navigate_back) |key| key.dispose();
        if (self.can_navigate_forward) |key| key.dispose();
        self.can_navigate_back = null;
        self.can_navigate_forward = null;
        self.editor_host = null;
    }

    fn activeTab(self: *HistoryService) ?NavigationPane {
        const host = (self.editor_host orelse return null).navigation;
        return host.active_pane(host.context, .model);
    }

    /// Upstream handleEditorCloseEventInReopen ignores move/replacement
    /// events and records the sequential tab index before it disappears.
    fn onDidCloseEditor(event: @import("../../editor/common/editorService.zig").IEditorCloseEvent, self: *HistoryService) !void {
        if (event.context == .REPLACE or event.context == .MOVE) return;
        if (!self.in_closed_batch) self.closed_batch_id +%= 1;
        if (!event.editor.canReopen()) return;
        const resource = event.editor.resource orelse return;
        const path = try self.allocator.dupe(u8, resource);
        errdefer self.allocator.free(path);
        try self.recordClosedEditor(.{
            .path = path,
            .group_id = event.group_id,
            .index = event.index,
            .sticky = event.sticky,
            .pinned = event.pinned,
            .batch_id = self.closed_batch_id,
        });
    }

    fn onActiveHistoryEditor(_: ?*EditorInput, self: *HistoryService) !void {
        try onHistoryVisibleEditorsChanged({}, self);
    }

    fn onHistoryVisibleEditorsChanged(_: void, self: *HistoryService) !void {
        const host = self.editor_host.?.navigation;
        const next = host.active_pane(host.context, .mounted);
        if (self.history_pane) |previous| {
            if (next == null or next.?.context != previous.context) self.detachHistoryTab();
        }
        if (self.history_pane == null) {
            if (next) |pane| {
                const disposal = try pane.on_will_dispose.listenSignal(self, onPaneWillDispose);
                errdefer disposal.dispose();
                try pane.subscribe(pane.context, self.selectionListener(), self.contentListener());
                self.pane_disposal = disposal;
                self.history_pane = pane;
                self.recordActiveNavigation(.PROGRAMMATIC);
            }
        }
        self.updateNavigationContext();
    }

    fn selectionListener(self: *HistoryService) NavigationPane.SelectionListener {
        return .{ .context = self, .callback = onHistorySelectionChanged };
    }

    fn contentListener(self: *HistoryService) NavigationPane.ContentListener {
        return .{ .context = self, .callback = onHistoryContentChanged };
    }

    fn onPaneWillDispose(self: *HistoryService) !void {
        self.detachHistoryTab();
    }

    fn detachHistoryTab(self: *HistoryService) void {
        const pane = self.history_pane orelse return;
        if (self.pane_disposal) |listener| listener.dispose();
        self.pane_disposal = null;
        pane.unsubscribe(pane.context, self.selectionListener(), self.contentListener());
        self.history_pane = null;
    }

    fn onHistoryContentChanged(context: *anyopaque) void {
        const self: *HistoryService = @ptrCast(@alignCast(context));
        self.recordActiveNavigation(.EDIT);
    }

    fn onHistorySelectionChanged(context: *anyopaque, reason: editor_common.EditorPaneSelectionChangeReason) void {
        const self: *HistoryService = @ptrCast(@alignCast(context));
        // Vim and other navigation sources record explicitly before moving.
        // A bare USER cursor move must not add a jump-list entry.
        if (reason == .USER) return;
        self.recordActiveNavigation(reason);
    }

    pub fn recordActiveNavigation(self: *HistoryService, reason: editor_common.EditorPaneSelectionChangeReason) void {
        if (self.history_navigating) return;
        const tab = self.activeTab() orelse return;
        const host = self.editor_host.?.navigation;
        const iface = (tab.selection(tab.context, self.allocator, true) catch return) orelse return;
        self.recordNavigation(host.active_group(host.context), tab.path, iface, tab.top_line, reason) catch {
            iface.dispose();
        };
    }

    pub const NavigationDirection = @import("../common/history.zig").NavigationDirection;

    pub fn interface(self: *HistoryService) @import("../common/history.zig").IHistoryService {
        return .{ .context = self, .add_fn = addResource, .navigate_fn = navigateHistory, .reopen_fn = reopen, .clear_recently_opened = clearRecent };
    }

    fn addResource(context: *anyopaque, path: []const u8) !void {
        const self: *HistoryService = @ptrCast(@alignCast(context));
        try self.add(path);
    }

    fn navigateHistory(context: *anyopaque, direction: NavigationDirection, filter: GoFilter) bool {
        const self: *HistoryService = @ptrCast(@alignCast(context));
        return self.navigate(direction, filter);
    }

    fn clearRecent(context: *anyopaque) void {
        const self: *HistoryService = @ptrCast(@alignCast(context));
        self.clearRecentlyOpened();
    }

    fn reopen(context: *anyopaque) bool {
        const self: *HistoryService = @ptrCast(@alignCast(context));
        return self.reopenLastClosedEditor();
    }

    fn activeStacks(self: *HistoryService) ?*EditorNavigationStacks {
        const host = self.editor_host orelse return null;
        const tab = self.activeTab();
        return switch (self.navigation_scope) {
            .DEFAULT => &self.default_stacks,
            .EDITOR_GROUP => self.group_stacks.get(host.navigation.active_group(host.navigation.context)),
            .EDITOR => if (tab) |active| self.editor_stacks.get(active.path) else null,
        };
    }

    fn updateNavigationContext(self: *HistoryService) void {
        const stack = if (self.activeStacks()) |stacks| &stacks.selections else null;
        if (self.can_navigate_back) |key| key.set(.{ .boolean = if (stack) |value| value.canGoBack() else false });
        if (self.can_navigate_forward) |key| key.set(.{ .boolean = if (stack) |value| value.canGoForward() else false });
    }

    fn isCurrentSelectionActive(self: *HistoryService, entry: *EditorNavigationStackEntry) bool {
        const tab = self.activeTab() orelse return false;
        const host = self.editor_host orelse return false;
        if (entry.group_id != host.navigation.active_group(host.navigation.context) or !text_files.samePath(self.allocator, host.io, tab.path, entry.path)) return false;
        const recorded = entry.selection orelse return false;
        const current = (tab.selection(tab.context, self.allocator, false) catch return false) orelse return false;
        defer current.dispose();
        return current.compare(&recorded) == .IDENTICAL;
    }

    pub fn navigate(self: *HistoryService, direction: NavigationDirection, filter: GoFilter) bool {
        if (self.editor_host == null) return false;
        // Preserve the explicit jump-list recording used by the terminal
        // editor: only append the current destination when it differs from
        // the unfiltered stop, so repeated Back keeps the forward history.
        if (filter == .NONE and direction == .back) {
            const current = if (self.activeStacks()) |stacks| stacks.selections.current() else null;
            if (current == null or !self.isCurrentSelectionActive(current.?)) self.recordActiveNavigation(.PROGRAMMATIC);
        }
        const stacks = self.activeStacks() orelse return false;
        const stack = stacks.stackFor(filter);
        defer self.updateNavigationContext();
        // Filtered stacks reveal the recorded selection first when an editor
        // has moved outside the current edit/navigation stop.
        if (filter != .NONE and direction != .last) {
            if (stack.current()) |entry| {
                if (!self.isCurrentSelectionActive(entry)) {
                    self.restoreNavigation(entry);
                    return true;
                }
            }
        }
        const entry = switch (direction) {
            .back => stack.goBack(),
            .forward => stack.goForward(),
            .previous => stack.goPrevious(),
            .last => stack.goLast(),
        } orelse return false;
        self.restoreNavigation(entry);
        return true;
    }

    pub fn goBackInHistory(self: *HistoryService) bool {
        return self.navigate(.back, .NONE);
    }

    pub fn goForwardInHistory(self: *HistoryService) bool {
        return self.navigate(.forward, .NONE);
    }

    /// Modal jump pickers borrow entries from the active navigation scope.
    pub fn navigationEntries(self: *HistoryService, filter: GoFilter) []const *EditorNavigationStackEntry {
        const stacks = self.activeStacks() orelse return &.{};
        return stacks.stackFor(filter).entries.items;
    }

    pub fn restoreEntry(self: *HistoryService, entry: *EditorNavigationStackEntry) void {
        const stacks = self.activeStacks() orelse return;
        const stack = &stacks.selections;
        const index = std.mem.indexOfScalar(*EditorNavigationStackEntry, stack.entries.items, entry) orelse return;
        stack.previous_cursor = stack.cursor;
        stack.cursor = index + 1;
        self.restoreNavigation(entry);
        self.updateNavigationContext();
    }

    fn restoreNavigation(self: *HistoryService, entry: *EditorNavigationStackEntry) void {
        if (self.history_navigating) return;
        self.history_navigating = true;
        defer self.history_navigating = false;

        const host = self.editor_host.?;
        const target = host.navigation.activate_group(host.navigation.context, entry.group_id);
        const active = self.activeTab();
        if (active == null or !text_files.samePath(self.allocator, host.io, active.?.path, entry.path)) {
            host.editors.openEditor(entry.path, .{ .preferred_group = .{ .specific = entry.group_id } }) catch |err| {
                if (self.activeTab()) |tab| tab.report_error(tab.context, err);
                return;
            };
        } else if (target) host.navigation.reveal_active(host.navigation.context);

        const tab = self.activeTab() orelse return;
        tab.restore(tab.context, if (entry.selection) |selection| selection.restore(.{}) else null, entry.top_view_line);
        host.layout.focusPart(.editor);
    }

    pub fn beginClosedBatch(self: *HistoryService) void {
        if (self.in_closed_batch) return;
        self.in_closed_batch = true;
        self.closed_batch_id +%= 1;
    }

    pub fn endClosedBatch(self: *HistoryService) void {
        self.in_closed_batch = false;
    }

    pub fn reopenLastClosedEditor(self: *HistoryService) bool {
        if (self.editor_host == null or self.closed_editors.items.len == 0) return false;
        const batch_id = self.closed_editors.items[self.closed_editors.items.len - 1].batch_id;
        var reopened = false;
        while (self.closed_editors.items.len > 0) {
            const last = self.closed_editors.items[self.closed_editors.items.len - 1];
            if (last.batch_id != batch_id) break;
            const closed = self.closed_editors.pop().?;
            defer self.allocator.free(closed.path);
            self.editor_host.?.editors.openEditor(closed.path, .{}) catch continue;
            const host = self.editor_host.?.navigation;
            host.restore_closed(host.context, closed.index, closed.pinned);
            reopened = true;
        }
        return reopened;
    }

    pub fn init(allocator: Allocator) HistoryService {
        return .{
            .allocator = allocator,
            .paths = .empty,
            .on_did_change_recent = .init(allocator),
            .entries = .empty,
            .default_stacks = EditorNavigationStacks.init(allocator),
            .group_stacks = std.AutoHashMap(editor_common.GroupIdentifier, *EditorNavigationStacks).init(allocator),
            .editor_stacks = std.StringHashMap(*EditorNavigationStacks).init(allocator),
            .closed_editors = .empty,
        };
    }

    pub fn deinit(self: *HistoryService) void {
        self.disposeEditorListeners();
        self.on_did_change_recent.deinit();
        if (self.save_listener) |listener| listener.dispose();
        self.save_listener = null;
        self.storage = null;
        if (self.configuration_listener) |listener| listener.dispose();
        self.configuration_listener = null;
        self.configuration_service = null;
        self.exclude_provider = null;
        if (self.exclude_matcher) |*matcher| matcher.deinit();
        self.exclude_matcher = null;
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
        self.default_stacks.deinit();
        var group_values = self.group_stacks.valueIterator();
        while (group_values.next()) |stacks| {
            stacks.*.deinit();
            self.allocator.destroy(stacks.*);
        }
        self.group_stacks.deinit();
        var editor_keys = self.editor_stacks.keyIterator();
        while (editor_keys.next()) |key| self.allocator.free(key.*);
        var editor_values = self.editor_stacks.valueIterator();
        while (editor_values.next()) |stacks| {
            stacks.*.deinit();
            self.allocator.destroy(stacks.*);
        }
        self.editor_stacks.deinit();
        for (self.closed_editors.items) |closed| self.allocator.free(closed.path);
        self.closed_editors.deinit(self.allocator);
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    pub fn setWorkspaceContext(self: *HistoryService, workspace: *WorkspaceContextService) void {
        self.workspace = workspace;
    }

    pub fn setStorageService(self: *HistoryService, storage: storage_mod.IStorageService) !void {
        const subscription = try storage.on_will_save_state.listenDisposable(self, onWillSaveState);
        if (self.save_listener) |listener| listener.dispose();
        self.save_listener = subscription;
        self.storage = storage;
    }

    fn onWillSaveState(_: storage_mod.IWillSaveStateEvent, self: *HistoryService) anyerror!void {
        self.saveState();
    }

    const navigation_scope_setting = "workbench.editor.navigationScope";

    pub fn bindConfiguration(self: *HistoryService, service: configuration.IConfigurationService) !void {
        const subscription = if (service.on_did_change_configuration) |changes|
            try changes.listenDisposable(self, onConfigurationChanged)
        else
            null;
        if (self.configuration_listener) |old| old.dispose();
        self.configuration_listener = subscription;
        self.configuration_service = service;
        try onConfigurationChanged(.{ .keys = &.{}, .source = .DEFAULT }, self);
    }

    fn onConfigurationChanged(change: configuration.Change, self: *HistoryService) !void {
        const reset = change.keys.len == 0;
        if (reset or configuration.affectsConfiguration(change, navigation_scope_setting)) {
            const scope = self.configuration_service.?.getString(navigation_scope_setting) orelse "";
            self.setNavigationScope(if (std.mem.eql(u8, scope, "editorGroup")) .EDITOR_GROUP else if (std.mem.eql(u8, scope, "editor")) .EDITOR else .DEFAULT);
        }
        if (reset or configuration.affectsConfiguration(change, "files.exclude") or configuration.affectsConfiguration(change, "search.exclude"))
            self.refreshExcludes();
    }

    pub const ExcludeProvider = struct {
        context: *anyopaque,
        get: *const fn (*anyopaque, Allocator) anyerror![]glob.ExcludeEntry,
    };

    /// Upstream `ExcludeResourceGlobMatcher`: `files.exclude`/`search.exclude`
    /// keep resources out of the recently opened list.
    pub fn setExcludeProvider(self: *HistoryService, provider: ExcludeProvider) void {
        self.exclude_provider = provider;
        if (self.exclude_matcher) |*matcher| matcher.deinit();
        self.exclude_matcher = null;
    }

    pub fn refreshExcludes(self: *HistoryService) void {
        if (self.exclude_matcher) |*matcher| matcher.deinit();
        self.exclude_matcher = null;
        self.removeExcludedFromHistory();
    }

    fn ensureExcludeMatcher(self: *HistoryService) void {
        if (self.exclude_matcher != null) return;
        const entries = if (self.exclude_provider) |provider|
            provider.get(provider.context, self.allocator) catch return
        else if (self.configuration_service) |service|
            @import("../../search/common/search.zig").getExcludes(self.allocator, service.getValue("files.exclude"), service.getValue("search.exclude")) catch return
        else
            return;
        defer freeExcludeEntries(self.allocator, entries);
        self.exclude_matcher = glob.parseExcludeExpression(self.allocator, entries, .{}) catch null;
    }

    fn included(self: *HistoryService, path: []const u8) bool {
        self.ensureExcludeMatcher();
        const matcher = if (self.exclude_matcher) |*value| value else return true;
        return !matcher.matches(path, std.fs.path.basename(path));
    }

    fn removeExcludedFromHistory(self: *HistoryService) void {
        if (!self.history_loaded) return;
        var changed = false;
        var index: usize = 0;
        while (index < self.paths.items.len) {
            if (self.included(self.paths.items[index])) {
                index += 1;
                continue;
            }
            const removed = self.paths.orderedRemove(index);
            self.allocator.free(removed);
            changed = true;
        }
        if (changed) self.on_did_change_recent.fire({}) catch {};
    }

    /// Upstream `onDidFilesChange` deletion handling: removes the file and any
    /// history entry beneath a deleted folder. The terminal watcher does not
    /// carry a case-sensitivity flag, so paths match exactly.
    /// Match the provider's URI identity and case rules, including deletes
    /// of a parent. Resolve CLI-relative entries without probing deleted files.
    pub fn onDidFilesChange(event: files.FileChangesEvent, self: *HistoryService) !void {
        if (!event.gotDeleted()) return;
        self.ensureHistoryLoaded();
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var changed = false;
        var index: usize = 0;
        while (index < self.paths.items.len) {
            defer _ = scratch.reset(.retain_capacity);
            const entry = self.paths.items[index];
            const path = if (self.editor_host) |host|
                try std.fs.path.resolve(arena, &.{ host.cwd, entry })
            else
                entry;
            const uri = try @import("../../../../base/common/stdUri.zig").encodedResource(arena, .{
                .scheme = "file",
                .path = .{ .raw = path },
            });
            if (event.contains(uri, &.{.DELETED})) {
                self.allocator.free(self.paths.orderedRemove(index));
                changed = true;
            } else {
                index += 1;
            }
        }
        if (changed) self.on_did_change_recent.fire({}) catch {};
    }

    /// Upstream `ensureHistoryLoaded`: on first use the stored recently-opened
    /// editors are loaded, then currently opened editors are appended.
    fn ensureHistoryLoaded(self: *HistoryService) void {
        if (self.history_loaded) return;
        self.history_loaded = true;
        self.loadHistoryFromStorage() catch {};
        self.seedOpenedEditors();
    }

    fn loadHistoryFromStorage(self: *HistoryService) !void {
        const storage = self.storage orelse return;
        const raw = storage.get(history_storage_key, .workspace, null) orelse return;
        const Entry = struct {
            editor: ?struct {
                resource: ?[]const u8 = null,
            } = null,
        };
        const parsed = std.json.parseFromSlice([]const Entry, self.allocator, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        defer parsed.deinit();
        for (parsed.value) |entry| {
            const editor = entry.editor orelse continue;
            const resource = editor.resource orelse continue;
            if (resource.len == 0) continue;
            try self.appendHistory(resource);
        }
    }

    fn seedOpenedEditors(self: *HistoryService) void {
        const host = self.editor_host orelse return;
        host.navigation.visit_paths(host.navigation.context, self, seedPath);
    }

    fn seedPath(context: *anyopaque, path: []const u8) void {
        const self: *HistoryService = @ptrCast(@alignCast(context));
        self.appendHistory(path) catch {};
    }

    fn appendHistory(self: *HistoryService, path: []const u8) !void {
        if (!self.included(path)) return;
        for (self.paths.items) |existing| {
            if (std.mem.eql(u8, existing, path)) return;
        }
        if (self.paths.items.len >= self.max) return;
        const copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(copy);
        try self.paths.append(self.allocator, copy);
    }

    fn saveState(self: *HistoryService) void {
        if (!self.history_loaded) return; // nothing to save because history was not used
        const storage = self.storage orelse return;
        const Entry = struct {
            editor: struct {
                resource: []const u8,
            },
        };
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(self.allocator);
        for (self.paths.items) |path| {
            entries.append(self.allocator, .{ .editor = .{ .resource = path } }) catch return;
        }
        const json = std.json.Stringify.valueAlloc(self.allocator, entries.items, .{}) catch return;
        defer self.allocator.free(json);
        storage.store(history_storage_key, .{ .string = json }, .workspace, .machine) catch {};
    }

    /// Moves `path` to the front, deduplicating by exact path.
    pub fn add(self: *HistoryService, path: []const u8) !void {
        if (self.workspaces) |workspaces| {
            if (std.fs.path.isAbsolute(path)) {
                try workspaces.addRecentlyOpened(.{ .kind = .file, .path = path });
            } else if (self.editor_host) |host| {
                const absolute = try text_files.absolutePath(self.allocator, host.io, path);
                defer self.allocator.free(absolute);
                try workspaces.addRecentlyOpened(.{ .kind = .file, .path = absolute });
            }
        }
        if (!self.included(path)) return;
        self.ensureHistoryLoaded();
        for (self.paths.items, 0..) |existing, index| {
            if (std.mem.eql(u8, existing, path)) {
                const owned = self.paths.orderedRemove(index);
                self.paths.insertAssumeCapacity(0, owned);
                break;
            }
        } else {
            const copy = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(copy);
            try self.paths.insert(self.allocator, 0, copy);
        }
        while (self.paths.items.len > self.max) {
            const removed = self.paths.pop().?;
            self.allocator.free(removed);
        }
    }

    /// Opened editors already in history keep their order. Append the
    /// remaining stored entries in MRU order as HistoryService.loadHistory does.
    pub fn loadHistory(self: *HistoryService, stored: []const []const u8) !void {
        for (stored) |path| {
            if (self.paths.items.len >= self.max) break;
            for (self.paths.items) |existing| {
                if (std.mem.eql(u8, path, existing)) break;
            } else {
                const copy = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(copy);
                try self.paths.append(self.allocator, copy);
            }
        }
    }

    pub fn remove(self: *HistoryService, path: []const u8) void {
        for (self.paths.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry, path)) {
                const removed = self.paths.orderedRemove(index);
                self.allocator.free(removed);
                return;
            }
        }
    }

    pub fn clearRecentlyOpened(self: *HistoryService) void {
        const had_entries = self.paths.items.len > 0;
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.clearRetainingCapacity();
        self.history_loaded = true;
        self.saveState();
        if (had_entries) self.on_did_change_recent.fire({}) catch {};
    }

    pub fn getHistory(self: *HistoryService) []const []u8 {
        self.ensureHistoryLoaded();
        return self.paths.items;
    }

    /// Upstream `getLastActiveWorkspaceRoot`. Terminal resources are local
    /// paths, so only the `file` scheme (with an empty authority) matches.
    pub fn getLastActiveWorkspaceRoot(self: *HistoryService, scheme_filter: ?[]const u8, authority_filter: ?[]const u8) ?[]const u8 {
        if (!matchesLocalResource(scheme_filter, authority_filter)) return null;
        const workspace = self.workspace orelse return null;
        const folders = workspace.getWorkspace().folders.items;
        if (folders.len == 0) return null;
        if (folders.len == 1) return folders[0].resource;

        self.ensureHistoryLoaded();
        for (self.paths.items) |path| {
            if (workspace.getWorkspaceFolder(path)) |folder| return folder.resource;
        }
        return folders[0].resource;
    }

    /// Upstream `getLastActiveFile`.
    pub fn getLastActiveFile(self: *HistoryService, scheme_filter: ?[]const u8, authority_filter: ?[]const u8) ?[]const u8 {
        if (!matchesLocalResource(scheme_filter, authority_filter)) return null;
        self.ensureHistoryLoaded();
        return if (self.paths.items.len > 0) self.paths.items[0] else null;
    }

    /// Upstream `getStack`: the configured navigation scope selects the stack
    /// used by every navigation operation.
    pub fn setNavigationScope(self: *HistoryService, scope: GoScope) void {
        if (self.navigation_scope == scope) return;
        self.navigation_scope = scope;
        self.clearNavigationStacks();
        self.updateNavigationContext();
    }

    fn clearNavigationStacks(self: *HistoryService) void {
        self.default_stacks.clear();
        var group_values = self.group_stacks.valueIterator();
        while (group_values.next()) |stacks| {
            stacks.*.deinit();
            self.allocator.destroy(stacks.*);
        }
        self.group_stacks.clearRetainingCapacity();
        var editor_keys = self.editor_stacks.keyIterator();
        while (editor_keys.next()) |key| self.allocator.free(key.*);
        var editor_values = self.editor_stacks.valueIterator();
        while (editor_values.next()) |stacks| {
            stacks.*.deinit();
            self.allocator.destroy(stacks.*);
        }
        self.editor_stacks.clearRetainingCapacity();
    }

    fn currentStacks(self: *HistoryService, group_id: editor_common.GroupIdentifier, path: []const u8) !*EditorNavigationStacks {
        return self.stacksForScope(self.navigation_scope, group_id, path);
    }

    fn stacksForScope(self: *HistoryService, scope: GoScope, group_id: editor_common.GroupIdentifier, path: []const u8) !*EditorNavigationStacks {
        switch (scope) {
            .DEFAULT => return &self.default_stacks,
            .EDITOR_GROUP => {
                if (self.group_stacks.get(group_id)) |stacks| return stacks;
                const stacks = try self.allocator.create(EditorNavigationStacks);
                errdefer self.allocator.destroy(stacks);
                stacks.* = EditorNavigationStacks.init(self.allocator);
                errdefer stacks.deinit();
                try self.group_stacks.put(group_id, stacks);
                return stacks;
            },
            .EDITOR => {
                if (self.editor_stacks.get(path)) |stacks| return stacks;
                const key = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(key);
                const stacks = try self.allocator.create(EditorNavigationStacks);
                errdefer self.allocator.destroy(stacks);
                stacks.* = EditorNavigationStacks.init(self.allocator);
                errdefer stacks.deinit();
                try self.editor_stacks.put(key, stacks);
                return stacks;
            },
        }
    }

    pub fn recordNavigation(
        self: *HistoryService,
        group_id: editor_common.GroupIdentifier,
        path: []const u8,
        selection: ?editor_common.IEditorPaneSelection,
        top_view_line: usize,
        reason: editor_common.EditorPaneSelectionChangeReason,
    ) !void {
        const entry = try self.allocator.create(EditorNavigationStackEntry);
        errdefer self.allocator.destroy(entry);
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        entry.* = .{ .group_id = group_id, .path = owned_path, .selection = selection, .top_view_line = top_view_line };
        const stacks = try self.currentStacks(group_id, path);
        try self.entries.append(self.allocator, entry);
        stacks.record(entry, reason);
        self.updateNavigationContext();
    }

    pub fn goBack(self: *HistoryService, scope: GoScope, filter: GoFilter, group_id: editor_common.GroupIdentifier, path: []const u8) ?*EditorNavigationStackEntry {
        const stacks = self.stacksForScope(scope, group_id, path) catch return null;
        return stacks.goBack(filter);
    }

    pub fn goForward(self: *HistoryService, scope: GoScope, filter: GoFilter, group_id: editor_common.GroupIdentifier, path: []const u8) ?*EditorNavigationStackEntry {
        const stacks = self.stacksForScope(scope, group_id, path) catch return null;
        return stacks.goForward(filter);
    }

    pub fn removeNavigationPath(self: *HistoryService, path: []const u8) void {
        self.default_stacks.removePath(path);
        var group_values = self.group_stacks.valueIterator();
        while (group_values.next()) |stacks| stacks.*.removePath(path);
        var editor_values = self.editor_stacks.valueIterator();
        while (editor_values.next()) |stacks| stacks.*.removePath(path);
        self.updateNavigationContext();
    }

    pub fn recordClosedEditor(self: *HistoryService, closed: ClosedEditor) !void {
        if (self.closed_editors.items.len >= 20) {
            const old = self.closed_editors.orderedRemove(0);
            self.allocator.free(old.path);
        }
        try self.closed_editors.append(self.allocator, closed);
    }

    pub fn clear(self: *HistoryService) void {
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.clearRetainingCapacity();
        self.default_stacks.clear();
        var group_values = self.group_stacks.valueIterator();
        while (group_values.next()) |stacks| stacks.*.clear();
        var editor_values = self.editor_stacks.valueIterator();
        while (editor_values.next()) |stacks| stacks.*.clear();
        for (self.closed_editors.items) |closed| self.allocator.free(closed.path);
        self.closed_editors.clearRetainingCapacity();
        self.updateNavigationContext();
    }
};

pub const EditorNavigationStacks = struct {
    allocator: Allocator,
    selections: EditorNavigationStack,
    edits: EditorNavigationStack,
    navigations: EditorNavigationStack,

    pub fn init(allocator: Allocator) EditorNavigationStacks {
        return .{
            .allocator = allocator,
            .selections = EditorNavigationStack.init(allocator),
            .edits = EditorNavigationStack.init(allocator),
            .navigations = EditorNavigationStack.init(allocator),
        };
    }

    pub fn deinit(self: *EditorNavigationStacks) void {
        self.selections.deinit();
        self.edits.deinit();
        self.navigations.deinit();
    }

    pub fn clear(self: *EditorNavigationStacks) void {
        self.selections.clear();
        self.edits.clear();
        self.navigations.clear();
    }

    fn stackFor(self: *EditorNavigationStacks, filter: GoFilter) *EditorNavigationStack {
        return switch (filter) {
            .NONE => &self.selections,
            .EDITS => &self.edits,
            .NAVIGATION => &self.navigations,
        };
    }

    pub fn record(self: *EditorNavigationStacks, entry: *EditorNavigationStackEntry, reason: editor_common.EditorPaneSelectionChangeReason) void {
        self.selections.record(entry);
        switch (reason) {
            .EDIT => self.edits.record(entry),
            .NAVIGATION, .JUMP => self.navigations.record(entry),
            else => {},
        }
    }

    pub fn goBack(self: *EditorNavigationStacks, filter: GoFilter) ?*EditorNavigationStackEntry {
        return self.stackFor(filter).goBack();
    }

    pub fn goForward(self: *EditorNavigationStacks, filter: GoFilter) ?*EditorNavigationStackEntry {
        return self.stackFor(filter).goForward();
    }

    pub fn removePath(self: *EditorNavigationStacks, path: []const u8) void {
        self.selections.removePath(path);
        self.edits.removePath(path);
        self.navigations.removePath(path);
    }
};

test "HistoryService: most-recent-first, dedupe, remove and cap" {
    var history = HistoryService.init(std.testing.allocator);
    defer history.deinit();
    history.max = 3;

    try history.add("/a");
    try history.add("/b");
    try history.add("/a");
    try std.testing.expectEqual(@as(usize, 2), history.getHistory().len);
    try std.testing.expectEqualStrings("/a", history.getHistory()[0]);
    try std.testing.expectEqualStrings("/b", history.getHistory()[1]);

    try history.add("/c");
    try history.add("/d");
    try std.testing.expectEqual(@as(usize, 3), history.getHistory().len);
    try std.testing.expectEqualStrings("/d", history.getHistory()[0]);
    try std.testing.expectEqualStrings("/c", history.getHistory()[1]);

    history.remove("/c");
    try std.testing.expectEqual(@as(usize, 2), history.getHistory().len);
}
