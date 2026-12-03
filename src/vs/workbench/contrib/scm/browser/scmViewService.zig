// Port of `src/vs/workbench/contrib/scm/browser/scmViewService.ts`.
//
// Active-repository selection is the upstream derived graph: focus and active
// editor events feed observables, `latestChangedValue` picks the most recent
// input, and the pinned observable overrides both. The native SCM registry
// stays an event stream (`onDidAddRepository`/`onDidRemoveRepository`), and
// repository visibility, sorting and persisted selection remain separate gaps.
//
// Terminal adaptation: `ISCMViewService.on_did_change_active_repository` is a
// port-only adapter for the TUI host, driven by an `autorun` over the portable
// active-repository observable. Portable consumers read the observable.
const std = @import("std");
const scm = @import("../common/scm.zig");
const editor_service = @import("../../../services/editor/common/editorService.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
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

pub const SCMViewService = struct {
    allocator: std.mem.Allocator,
    scm_service: scm.ISCMService,
    editor_service: editor_service.IEditorService,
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
        self.active_adapter.destroy();
        self.active_repository_observable.destroy();
        self.latest_repository_observable.destroy();
        self.active_editor_repository_observable.destroy();
        self.pinned_observable.destroy();
        self.active_editor_observable.destroy();
        self.focused_observable.destroy();
        for (self.subscriptions) |subscription| if (subscription) |value| value.dispose();
        self.on_did_focus_repository.deinit();
        self.on_did_change_active_repository.deinit();
        self.allocator.destroy(self);
    }

    pub fn observable(self: *SCMViewService) Observable(?scm.ActiveRepository) {
        return self.active_repository_observable.observable();
    }

    pub fn activeRepository(self: *SCMViewService) ?scm.ActiveRepository {
        const value = self.active_repository_observable.observable().get();
        if (value == null) {
            std.debug.print("SCMDBG active null repos={d} focused={?s}\n", .{ self.scm_service.repositories().len, if (self.focused_repository) |f| f.id else null });
        }
        return value;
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

    fn onDidAddRepository(repository: *scm.ISCMRepository, self: *SCMViewService) !void {
        if (self.focused_repository == null and !repository.provider.is_hidden) self.focus(repository);
    }

    fn onDidRemoveRepository(repository: *scm.ISCMRepository, self: *SCMViewService) !void {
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
        for (self.scm_service.repositories()) |repository| {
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
            .focused_repository_fn = focusedRepositoryThunk,
            .focus_fn = focusThunk,
            .pin_active_repository_fn = pinActiveRepositoryThunk,
            .on_did_change_active_repository = &self.on_did_change_active_repository,
            .on_did_focus_repository = &self.on_did_focus_repository,
        };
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
