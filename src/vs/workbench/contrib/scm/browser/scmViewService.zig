// Port of `src/vs/workbench/contrib/scm/browser/scmViewService.ts`.
//
// Active-repository selection is the upstream derived graph: focus and active
// editor events feed observables, `latestChangedValue` picks the most recent
// input, and the pinned observable overrides both. The native SCM registry
// stays an event stream (`onDidAddRepository`/`onDidRemoveRepository`), and
// the selection order determines visible repositories in discovery mode.
// Terminal removal is delivered before borrowed provider pointers are freed.
// Sorting by name/path and persisted selection remain separate gaps.
//
// Terminal adaptation: `ISCMViewService.on_did_change_active_repository` is a
// port-only adapter for the TUI host, driven by an `autorun` over the portable
// active-repository observable. Portable consumers read the observable.
const std = @import("std");
const scm = @import("../common/scm.zig");
const editor_service = @import("../../../services/editor/common/editorService.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const events = @import("../../../../base/common/event.zig");
const uri_util = @import("../../../../base/common/stdUri.zig");
const observable = @import("../../../../base/common/observable.zig");
const observableFromEvent = @import("../../../../base/common/observableInternal/observables/observableFromEvent.zig");
const derivedModule = @import("../../../../base/common/observableInternal/observables/derived.zig");
const autorunModule = @import("../../../../base/common/observableInternal/reactions/autorun.zig");
const latestChanged = @import("../../../../base/common/observableInternal/experimental/utils.zig");
const deps = @import("../../../../base/common/observableInternal/commonFacade/deps.zig");
const observableValueModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");

const Observable = observable.Observable;
const ObservableValue = observableValueModule.ObservableValue;
const Derived = derivedModule.Derived;

const EditorRepositoryContext = struct {
    owner: *SCMViewService,
    last_repository: ?*scm.ISCMRepository = null,

    fn destroy(context: *anyopaque) void {
        const typed: *EditorRepositoryContext = @ptrCast(@alignCast(context));
        typed.owner.allocator.destroy(typed);
    }
};

const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const descriptors = @import("../../../../platform/instantiation/common/descriptors.zig");

/// RepositoryPicker.pickRepository returns through a continuation in the
/// terminal. Quick Input borrows the items until accept or cancellation, so
/// their text must survive removal of any provider while the picker is open.
pub const RepositoryPicker = struct {
    const Selected = *const fn (scm.ISCMViewService, ?*scm.ISCMRepository) void;
    pub const descriptor = descriptors.SyncDescriptor(RepositoryPicker){
        .create = create,
        .dispose = dispose,
        .dependencies = &.{
            descriptors.dependency(quick_input.quick_input_service_id),
            descriptors.dependency(scm.scm_view_service_id),
        },
    };

    arena: std.heap.ArenaAllocator,
    input: quick_input.IQuickInputService,
    views: scm.ISCMViewService,
    selected: Selected = undefined,
    choices: []const *scm.ISCMRepository = &.{},
    items: []const quick_input.QuickPickItem = &.{},

    fn create(allocator: std.mem.Allocator, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !*RepositoryPicker {
        const input = try accessor.get(quick_input.quick_input_service_id);
        const views = try accessor.get(scm.scm_view_service_id);
        const self = try allocator.create(RepositoryPicker);
        self.* = .{ .arena = .init(allocator), .input = input.*, .views = views.* };
        return self;
    }

    fn dispose(allocator: std.mem.Allocator, self: *RepositoryPicker) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    /// Takes ownership of this one-shot picker, including on failure.
    pub fn pickRepository(self: *RepositoryPicker, placeholder: []const u8, auto_description: []const u8, selected: Selected) !void {
        errdefer dispose(self.arena.child_allocator, self);
        self.selected = selected;
        const allocator = self.arena.allocator();
        self.choices = try self.views.repositories(allocator);
        const items = try allocator.alloc(quick_input.QuickPickItem, self.choices.len + 2);
        self.items = items;
        items[0] = .{ .item = .{ .id = "auto", .label = "Auto", .description = auto_description } };
        items[1] = .{ .separator = .{ .label = "" } };
        const active = self.views.activeRepository();
        const pinned = if (active) |value| if (value.pinned) value.repository else null else null;
        var active_id: ?[]const u8 = if (pinned == null) "auto" else null;
        for (self.choices, items[2..]) |repository, *item| {
            const id = try allocator.dupe(u8, repository.id);
            if (repository == pinned) active_id = id;
            item.* = .{ .item = .{
                .id = id,
                .label = try allocator.dupe(u8, repository.provider.name),
                .description = try allocator.dupe(u8, repository.provider.root_path orelse ""),
            } };
        }
        try self.input.pick(items, .{ .placeholder = placeholder, .active_id = active_id }, finish, self);
    }

    fn finish(context: *anyopaque, picked: ?*const quick_input.Item) !void {
        const self: *RepositoryPicker = @ptrCast(@alignCast(context));
        defer dispose(self.arena.child_allocator, self);
        const item = picked orelse return;
        if (std.mem.eql(u8, item.id, "auto")) return self.selected(self.views, null);
        // An unregistered repository no longer owns its borrowed pointer.
        // Compare against live registrations before following the selection.
        for (self.choices, self.items[2..]) |original, choice| {
            if (!std.mem.eql(u8, choice.item.id, item.id)) continue;
            for (try self.views.repositories(self.arena.allocator())) |live| {
                if (live == original and std.mem.eql(u8, live.id, item.id)) return self.selected(self.views, live);
            }
            return;
        }
    }
};

pub const SCMViewService = struct {
    allocator: std.mem.Allocator,
    scm_service: scm.ISCMService,
    editor_service: editor_service.IEditorService,
    visible: std.ArrayList(scm.ISCMRepository) = .empty,
    single_selection: bool = false,
    visibility_task: dispatch.Task = .{},
    pending_added: std.ArrayList(*scm.ISCMRepository) = .empty,
    on_did_change_visible_repositories: events.Emitter(scm.VisibleRepositoryChange),
    focused_repository: ?*scm.ISCMRepository = null,
    editor_context: ?*EditorRepositoryContext = null,
    on_did_change_active_repository: events.Emitter(?scm.ActiveRepository),
    on_did_focus_repository: events.Emitter(?*scm.ISCMRepository),
    subscriptions: [2]?events.SignalSubscription = @splat(null),

    focused_observable: *observableFromEvent.FromEventObservable(?*scm.ISCMRepository, ?*scm.ISCMRepository),
    active_editor_observable: *observableFromEvent.FromEventObservable(?*EditorInput, ?*EditorInput),
    active_editor_repository_observable: *Derived(?*scm.ISCMRepository, void, void),
    pinned_observable: *ObservableValue(?*scm.ISCMRepository, void),
    latest_repository_observable: *latestChanged.LatestChangedValue(?*scm.ISCMRepository),
    active_repository_observable: *Derived(?scm.ActiveRepository, void, void),
    active_adapter: *autorunModule.AutorunObserver(void),
    active_adapter_value: ?scm.ActiveRepository = null,

    pub fn create(allocator: std.mem.Allocator, service: scm.ISCMService, editors: editor_service.IEditorService) !*SCMViewService {
        const self = try allocator.create(SCMViewService);
        self.* = .{
            .allocator = allocator,
            .scm_service = service,
            .editor_service = editors,
            .on_did_change_active_repository = .init(allocator),
            .on_did_focus_repository = .init(allocator),
            .on_did_change_visible_repositories = .init(allocator),
            .focused_observable = undefined,
            .active_editor_observable = undefined,
            .active_editor_repository_observable = undefined,
            .pinned_observable = undefined,
            .latest_repository_observable = undefined,
            .active_repository_observable = undefined,
            .active_adapter = undefined,
        };
        errdefer {
            for (self.subscriptions) |subscription| if (subscription) |value| value.dispose();
            self.visible.deinit(self.allocator);
            self.on_did_change_visible_repositories.deinit();
            self.on_did_focus_repository.deinit();
            self.on_did_change_active_repository.deinit();
            allocator.destroy(self);
        }

        self.focused_observable = try observableFromEvent.observableFromEventOpts(
            ?*scm.ISCMRepository,
            ?*scm.ISCMRepository,
            allocator,
            .{ .debug_name = "SCMViewService.focusedRepository", .equality = alwaysDifferent(?*scm.ISCMRepository) },
            &self.on_did_focus_repository,
            self,
            focusedValue,
            null,
        );
        errdefer self.focused_observable.destroy();

        self.active_editor_observable = try observableFromEvent.observableFromEventOpts(
            ?*EditorInput,
            ?*EditorInput,
            allocator,
            .{ .debug_name = "SCMViewService.activeEditor", .equality = alwaysDifferent(?*EditorInput) },
            editors.on_did_active_editor_change,
            self,
            activeEditorValue,
            null,
        );
        errdefer self.active_editor_observable.destroy();

        self.pinned_observable = try observableValueModule.observableValue(?*scm.ISCMRepository, void, allocator, "SCMViewService.pinnedRepository", null, null);
        errdefer self.pinned_observable.destroy();

        const editor_context = try allocator.create(EditorRepositoryContext);
        var editor_context_owned = true;
        errdefer if (editor_context_owned) allocator.destroy(editor_context);
        editor_context.* = .{ .owner = self };
        self.editor_context = editor_context;
        self.active_editor_repository_observable = try derivedModule.derivedOpts(
            ?*scm.ISCMRepository,
            allocator,
            .{
                .debug_name = "SCMViewService.activeEditorRepository",
                // Upstream returns a fresh Object.create(repository) so
                // reactivating the same repository still changes the latest
                // input. Zig has no object identity; always reporting a change
                // preserves that ordering, and the cached last value keeps
                // non-repository editors from clearing the selection.
                .equality = activeEditorRepositoryEquals,
                .on_destroy = EditorRepositoryContext.destroy,
                .on_destroy_context = editor_context,
            },
            editor_context,
            activeEditorRepository,
            null,
        );
        editor_context_owned = false;
        errdefer self.active_editor_repository_observable.destroy();

        const inputs = [_]Observable(?*scm.ISCMRepository){
            self.active_editor_repository_observable.observable(),
            self.focused_observable.observable(),
        };
        self.latest_repository_observable = try latestChanged.latestChangedValue(?*scm.ISCMRepository, allocator, &inputs);
        errdefer self.latest_repository_observable.destroy();

        self.active_repository_observable = try derivedModule.derivedOpts(
            ?scm.ActiveRepository,
            allocator,
            .{ .debug_name = "SCMViewService.activeRepository", .equality = activeRepositoryEquals },
            self,
            activeRepositoryValue,
            null,
        );
        errdefer self.active_repository_observable.destroy();

        self.active_adapter = try autorunModule.autorun(allocator, self, ActiveAdapter.run, null);
        errdefer self.active_adapter.destroy();

        self.subscriptions[0] = try service.on_did_add_repository.listenDisposable(self, onDidAddRepository);
        self.subscriptions[1] = try service.on_did_remove_repository.listenDisposable(self, onDidRemoveRepository);
        for (service.repositories()) |repository| {
            if (service.getRepository(repository.id)) |repo| try onDidAddRepository(repo, self);
        }
        return self;
    }

    pub fn destroy(self: *SCMViewService) void {
        self.visibility_task.detach();
        self.pending_added.deinit(self.allocator);
        self.active_adapter.destroy();
        self.active_repository_observable.destroy();
        self.latest_repository_observable.destroy();
        self.active_editor_repository_observable.destroy();
        self.pinned_observable.destroy();
        self.active_editor_observable.destroy();
        self.focused_observable.destroy();
        for (self.subscriptions) |subscription| if (subscription) |value| value.dispose();
        self.visible.deinit(self.allocator);
        self.on_did_change_visible_repositories.deinit();
        self.on_did_focus_repository.deinit();
        self.on_did_change_active_repository.deinit();
        self.allocator.destroy(self);
    }

    pub fn observable(self: *SCMViewService) Observable(?scm.ActiveRepository) {
        return self.active_repository_observable.observable();
    }

    pub fn activeRepository(self: *SCMViewService) ?scm.ActiveRepository {
        return self.active_repository_observable.observable().get();
    }

    fn focusedValue(context: *SCMViewService, _: ?(?*scm.ISCMRepository)) anyerror!?*scm.ISCMRepository {
        return context.focused_repository;
    }

    fn activeEditorValue(context: *SCMViewService, _: ?(?*EditorInput)) anyerror!?*EditorInput {
        return context.editor_service.activeEditor();
    }

    fn activeEditorRepository(context: *EditorRepositoryContext, reader: *derivedModule.DerivedReader(void)) !?*scm.ISCMRepository {
        const typed = context;
        const input = typed.owner.active_editor_observable.observable().read(reader);
        const resource = if (input) |editor| editor.resource orelse return typed.last_repository else return typed.last_repository;
        var scratch = std.heap.ArenaAllocator.init(typed.owner.allocator);
        defer scratch.deinit();
        const path = if (std.fs.path.isAbsolute(resource)) resource else blk: {
            const uri = std.Uri.parse(resource) catch return typed.last_repository;
            if (!std.mem.eql(u8, uri.scheme, "file")) return typed.last_repository;
            break :blk try uri_util.fsPath(uri, scratch.allocator());
        };
        const repository = typed.owner.scm_service.getRepositoryByPath(path) orelse {
            return typed.last_repository;
        };
        typed.last_repository = repository;
        return repository;
    }

    fn activeRepositoryValue(context: *SCMViewService, reader: *derivedModule.DerivedReader(void)) !?scm.ActiveRepository {
        const latest = context.latest_repository_observable.observable().read(reader);
        const pinned = context.pinned_observable.observable().read(reader);
        const repository = pinned orelse latest orelse return null;
        return .{ .repository = repository, .pinned = pinned != null };
    }

    /// Upstream returns a fresh `Object.create(repository)` when a repository
    /// is found, so reactivating the same repository changes `latestChangedValue`;
    /// a non-repository editor returns the cached last value and must not
    /// override a focused repository. Null-to-null therefore suppresses while
    /// equal non-null repositories always report a change.
    fn activeEditorRepositoryEquals(a: ?*scm.ISCMRepository, b: ?*scm.ISCMRepository) bool {
        if (a == null or b == null) return a == null and b == null;
        return false;
    }

    fn activeRepositoryEquals(a: ?scm.ActiveRepository, b: ?scm.ActiveRepository) bool {
        if (a == null or b == null) return a == null and b == null;
        return a.?.repository == b.?.repository and a.?.pinned == b.?.pinned;
    }

    const ActiveAdapter = struct {
        fn run(context: *SCMViewService, reader: *autorunModule.AutorunReader) !void {
            const next = context.active_repository_observable.observable().read(reader);
            const changed = !activeRepositoryEquals(context.active_adapter_value, next);
            context.active_adapter_value = next;
            if (changed) try context.on_did_change_active_repository.fire(next);
        }
    };

    fn visibleRepositories(context: *anyopaque) []const scm.ISCMRepository {
        const self: *SCMViewService = @ptrCast(@alignCast(context));
        return self.visible.items;
    }

    fn indexOf(entries: []const scm.ISCMRepository, repository: *scm.ISCMRepository) ?usize {
        for (entries, 0..) |entry, index| if (entry.context == repository.context) return index;
        return null;
    }

    /// Event.debounce(onDidChangeRepositories, 0) in a hosted window.
    /// Standalone callers without an event loop deliver events inline.
    pub fn attachWindow(self: *SCMViewService, window: *dispatch.Queue) void {
        self.visibility_task = .{ .queue = window, .context = self, .run = deliverChanges };
    }

    fn deliverChanges(context: *anyopaque, _: i64, _: bool) bool {
        const self: *SCMViewService = @ptrCast(@alignCast(context));
        self.flushChanges(null) catch {};
        return true;
    }

    fn flushChanges(self: *SCMViewService, removed: ?*scm.ISCMRepository) !void {
        self.visibility_task.cancel();
        var added = self.pending_added;
        self.pending_added = .empty;
        defer added.deinit(self.allocator);
        var published = removed;
        if (removed) |repository| {
            if (std.mem.indexOfScalar(*scm.ISCMRepository, added.items, repository)) |index| {
                _ = added.orderedRemove(index);
                published = null;
            }
        }
        try self.on_did_change_visible_repositories.fire(.{
            .added = added.items,
            .removed = if (published) |repository| &.{repository} else &.{},
        });
    }

    pub fn setVisibleRepositories(self: *SCMViewService, selection: []const scm.ISCMRepository) !void {
        if (self.pending_added.items.len > 0) try self.flushChanges(null);
        const a = self.allocator;
        var next: std.ArrayList(scm.ISCMRepository) = .empty;
        defer next.deinit(a);
        var added: std.ArrayList(*scm.ISCMRepository) = .empty;
        defer added.deinit(a);
        var removed: std.ArrayList(*scm.ISCMRepository) = .empty;
        defer removed.deinit(a);
        for (selection) |entry| {
            const repository = self.scm_service.getRepository(entry.id) orelse continue;
            if (repository.provider.is_hidden or indexOf(next.items, repository) != null) continue;
            try next.append(a, repository.*);
            if (indexOf(self.visible.items, repository) == null) try added.append(a, repository);
            if (self.single_selection) break;
        }
        for (self.visible.items) |entry| {
            const repository = self.scm_service.getRepository(entry.id) orelse continue;
            if (indexOf(next.items, repository) == null) try removed.append(a, repository);
        }
        std.mem.swap(std.ArrayList(scm.ISCMRepository), &next, &self.visible);
        if (added.items.len == 0 and removed.items.len == 0) return;
        try self.on_did_change_visible_repositories.fire(.{ .added = added.items, .removed = removed.items });
        if (self.focused_repository) |focused| {
            if (indexOf(self.visible.items, focused) == null) {
                if (self.firstRepository()) |first| self.focus(first) else {
                    self.focused_repository = null;
                    try self.on_did_focus_repository.fire(null);
                }
            }
        }
    }

    pub fn setSingleSelection(self: *SCMViewService, single: bool) !void {
        if (self.single_selection == single) return;
        self.single_selection = single;
        if (single and self.visible.items.len > 1) {
            try self.setVisibleRepositories(self.visible.items[0..1]);
        } else if (!single and self.scm_service.repositoryCount() > 1) {
            try self.setVisibleRepositories(self.scm_service.repositories());
        }
    }

    fn onDidAddRepository(repository: *scm.ISCMRepository, self: *SCMViewService) !void {
        if (repository.provider.is_hidden) return;
        if (!self.single_selection or self.visible.items.len == 0) {
            try self.visible.append(self.allocator, repository.*);
            if (self.visibility_task.queue != null) {
                try self.pending_added.append(self.allocator, repository);
                self.visibility_task.post();
            } else try self.on_did_change_visible_repositories.fire(.{ .added = &.{repository} });
        }
        if (self.focused_repository == null) self.focus(repository);
    }

    fn onDidRemoveRepository(repository: *scm.ISCMRepository, self: *SCMViewService) !void {
        if (indexOf(self.visible.items, repository)) |index| {
            _ = self.visible.orderedRemove(index);
            if (self.visible.items.len == 0) {
                for (self.scm_service.repositories()) |entry| {
                    if (entry.provider.is_hidden) continue;
                    const replacement = self.scm_service.getRepository(entry.id) orelse continue;
                    try self.pending_added.append(self.allocator, replacement);
                    try self.visible.append(self.allocator, entry);
                    break;
                }
            }
            // Flush removals before the registry frees the borrowed repository.
            try self.flushChanges(repository);
        }
        if (self.pinned_observable.get() == repository) self.pinned_observable.set(null, null, null);
        if (self.focused_repository == repository) {
            self.focused_repository = null;
            if (self.firstRepository()) |first| {
                self.focus(first);
            } else {
                try self.on_did_focus_repository.fire(null);
            }
        }
        // The active-editor cache must not retain a removed repository. Seed it
        // with the surviving focus/first repository instead of null so the
        // latest-changed input keeps a valid selection.
        if (self.editor_context) |context| {
            if (context.last_repository == repository) {
                context.last_repository = self.focused_repository orelse self.firstRepository();
                self.active_editor_repository_observable.observable().reportChanges();
            }
        }
    }

    fn firstRepository(self: *SCMViewService) ?*scm.ISCMRepository {
        for (self.visible.items) |repository| {
            if (!repository.provider.is_hidden) return self.scm_service.getRepository(repository.id);
        }
        return null;
    }

    pub fn focus(self: *SCMViewService, repository: *scm.ISCMRepository) void {
        if (repository.provider.is_hidden or self.scm_service.getRepository(repository.id) != repository) return;
        self.focused_repository = repository;
        self.on_did_focus_repository.fire(repository) catch {};
    }

    pub fn pinActiveRepository(self: *SCMViewService, repository: ?*scm.ISCMRepository) void {
        if (repository) |value| {
            if (self.scm_service.getRepository(value.id) != value) return;
        }
        self.pinned_observable.set(repository, null, null);
    }

    pub fn interface(self: *SCMViewService) scm.ISCMViewService {
        return .{
            .context = self,
            .active_repository = self.observable(),
            .repositories_fn = repositories,
            .visible_repositories_fn = visibleRepositories,
            .on_did_change_visible_repositories = &self.on_did_change_visible_repositories,
            .focused_repository_fn = focusedRepositoryThunk,
            .focus_fn = focusThunk,
            .pin_active_repository_fn = pinActiveRepositoryThunk,
            .on_did_change_active_repository = &self.on_did_change_active_repository,
            .on_did_focus_repository = &self.on_did_focus_repository,
        };
    }

    fn repositories(context: *anyopaque, allocator: std.mem.Allocator) ![]const *scm.ISCMRepository {
        const self: *SCMViewService = @ptrCast(@alignCast(context));
        var result: std.ArrayList(*scm.ISCMRepository) = .empty;
        errdefer result.deinit(allocator);
        for (self.scm_service.repositories()) |repository| {
            if (repository.provider.is_hidden) continue;
            const registered = self.scm_service.getRepository(repository.id) orelse continue;
            try result.append(allocator, registered);
        }
        return result.toOwnedSlice(allocator);
    }

    fn focusedRepositoryThunk(context: *anyopaque) ?*scm.ISCMRepository {
        const self: *SCMViewService = @ptrCast(@alignCast(context));
        return self.focused_repository;
    }

    fn focusThunk(context: *anyopaque, repository: *scm.ISCMRepository) void {
        const self: *SCMViewService = @ptrCast(@alignCast(context));
        self.focus(repository);
    }

    fn pinActiveRepositoryThunk(context: *anyopaque, repository: ?*scm.ISCMRepository) void {
        const self: *SCMViewService = @ptrCast(@alignCast(context));
        self.pinActiveRepository(repository);
    }
};

fn alwaysDifferent(comptime T: type) deps.EqualityComparer(T) {
    return struct {
        fn equals(_: T, _: T) bool {
            return false;
        }
    }.equals;
}
