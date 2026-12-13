// Port of `src/vs/workbench/contrib/scm/browser/activity.ts`.
//
// `SCMActiveRepositoryController` is the derived upstream graph: the visible
// repository list, active provider metadata, count badge, status-bar command
// list and history ref feed observables/derived values, and three autoruns
// publish the activity badge, status-bar entries and active-repository context
// keys. Terminal adaptations:
// - The status bar keeps the multi-entry reconciliation (`status.scm.0`,
//   `status.scm.1`, ...), including the provider chooser entry.
// - The activity service replaces badges by id, so the badge autorun uses a
//   stable id instead of a per-run disposable.
// - There is no title service; title variables remain unported.
const std = @import("std");
const scm = @import("../common/scm.zig");
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;
const statusbar = @import("../../../browser/parts/statusbar/statusbarPart.zig");
const statusbar_api = @import("../../../services/statusbar/browser/statusbar.zig");
const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
const event = @import("../../../../base/common/event.zig");
const observable = @import("../../../../base/common/observable.zig");
const observableFromEvent = @import("../../../../base/common/observableInternal/observables/observableFromEvent.zig");
const derivedModule = @import("../../../../base/common/observableInternal/observables/derived.zig");
const autorunModule = @import("../../../../base/common/observableInternal/reactions/autorun.zig");
const deps = @import("../../../../base/common/observableInternal/commonFacade/deps.zig");
const platformObservable = @import("../../../../platform/observable/common/platformObservableUtils.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");

const Observable = observable.Observable;
const Derived = derivedModule.Derived;
const FromEventObservable = observableFromEvent.FromEventObservable;

pub const CountBadgeMode = enum { all, focused, off };

const StatusEntry = struct {
    accessor: statusbar.EntryAccessor,
    id: []u8,
};

const StatusState = struct {
    active: ?scm.ActiveRepository = null,
    commands: []const @import("../../../../editor/common/languages.zig").Command = &.{},
    visible_count: usize = 0,
};

/// Upstream `Codicon.repo` and `Codicon.repoPinned` labels. The terminal
/// provider contract has no ThemeIcon, so only the pinned state changes the
/// icon.
const icon_repo = "$(repo)";
const icon_repo_pinned = "$(repo-pinned)";

pub const SCMActiveRepositoryController = struct {
    allocator: std.mem.Allocator,
    scm_service: scm.ISCMService,
    scm_view_service: scm.ISCMViewService,
    activity_service: *ActivityService,
    statusbar_service: *statusbar.StatusbarService,
    status_entries: std.array_list.Managed(StatusEntry),
    provider_entry: ?statusbar.EntryAccessor = null,
    status_arenas: [2]std.heap.ArenaAllocator,
    status_generation: usize = 0,
    configuration_service: ?*ConfigurationService = null,
    count_badge_config: ?*platformObservable.ConfigurationObservable(CountBadgeMode) = null,
    count_badge_reaction: ?*autorunModule.AutorunObserver(void) = null,
    count_badge_mode: *@import("../../../../base/common/observableInternal/observables/observableValue.zig").ObservableValue(CountBadgeMode, void) = undefined,
    count: usize = 0,
    badge_buffer: [32]u8 = undefined,
    context_keys: ?contextkey.IContextKeyService = null,
    active_name_key: ?contextkey.IContextKey = null,
    branch_name_key: ?contextkey.IContextKey = null,

    selection_observable: ?*FromEventObservable(scm.VisibleRepositoryChange, void) = null,
    added_observable: *FromEventObservable(*scm.ISCMRepository, []const scm.ISCMRepository),
    removed_observable: *FromEventObservable(*scm.ISCMRepository, []const scm.ISCMRepository),
    // Keep the array returned by the observable valid while the view service
    // coalesces changes to its own selection for the next window turn.
    visible_entries: std.ArrayList(scm.ISCMRepository) = .empty,
    visible_repositories: *Derived([]const scm.ISCMRepository, void, void),
    resource_signal: *FromEventObservable(void, void),
    count_badge: *Derived(usize, void, void),
    badge_autorun: *autorunModule.AutorunObserver(void),
    status_autorun: *autorunModule.AutorunObserver(void),
    context_autorun: *autorunModule.AutorunObserver(void),

    pub fn create(
        allocator: std.mem.Allocator,
        service: scm.ISCMService,
        views: scm.ISCMViewService,
        resource_events: *event.Emitter(void),
        activity_service: *ActivityService,
        statusbar_service: *statusbar.StatusbarService,
        config: ?*ConfigurationService,
        context_keys: ?contextkey.IContextKeyService,
    ) !*SCMActiveRepositoryController {
        const self = try allocator.create(SCMActiveRepositoryController);
        self.* = .{
            .allocator = allocator,
            .scm_service = service,
            .scm_view_service = views,
            .activity_service = activity_service,
            .statusbar_service = statusbar_service,
            .status_entries = std.array_list.Managed(StatusEntry).init(allocator),
            .status_arenas = .{ std.heap.ArenaAllocator.init(allocator), std.heap.ArenaAllocator.init(allocator) },
            .context_keys = context_keys,
            .added_observable = undefined,
            .removed_observable = undefined,
            .visible_repositories = undefined,
            .resource_signal = undefined,
            .count_badge = undefined,
            .badge_autorun = undefined,
            .status_autorun = undefined,
            .context_autorun = undefined,
        };
        errdefer {
            for (&self.status_arenas) |*arena| arena.deinit();
            self.visible_entries.deinit(allocator);
            self.status_entries.deinit();
            allocator.destroy(self);
        }

        self.count_badge_mode = try @import("../../../../base/common/observableInternal/observables/observableValue.zig").observableValue(CountBadgeMode, void, allocator, "SCMActiveRepositoryController.countBadgeConfig", .all, null);
        errdefer self.count_badge_mode.destroy();

        if (views.on_did_change_visible_repositories) |changes| {
            self.selection_observable = try observableFromEvent.observableFromEventOpts(scm.VisibleRepositoryChange, void, allocator, .{ .debug_name = "SCMVisibleRepositories.selection", .equality = deps.alwaysFalse(void) }, changes, self, selectionValue, null);
        }
        errdefer if (self.selection_observable) |obs| obs.destroy();
        self.added_observable = try observableFromEvent.observableFromEventOpts(
            *scm.ISCMRepository,
            []const scm.ISCMRepository,
            allocator,
            .{ .debug_name = "SCMVisibleRepositories.added" },
            service.on_did_add_repository,
            self,
            repositoriesValue,
            null,
        );
        errdefer self.added_observable.destroy();
        self.removed_observable = try observableFromEvent.observableFromEventOpts(
            *scm.ISCMRepository,
            []const scm.ISCMRepository,
            allocator,
            .{ .debug_name = "SCMVisibleRepositories.removed" },
            service.on_did_remove_repository,
            self,
            repositoriesValue,
            null,
        );
        errdefer self.removed_observable.destroy();
        self.visible_repositories = try derivedModule.derivedOpts(
            []const scm.ISCMRepository,
            allocator,
            .{ .debug_name = "SCMVisibleRepositories", .equality = deps.alwaysFalse([]const scm.ISCMRepository) },
            self,
            visibleRepositoriesValue,
            null,
        );
        errdefer self.visible_repositories.destroy();

        self.resource_signal = try observableFromEvent.observableFromEventOpts(
            void,
            void,
            allocator,
            .{ .debug_name = "SCM.resourceChanges", .equality = deps.alwaysFalse(void) },
            resource_events,
            self,
            resourceValue,
            null,
        );
        errdefer self.resource_signal.destroy();

        self.count_badge = try derivedModule.derivedOpts(
            usize,
            allocator,
            .{ .debug_name = "SCMActiveRepositoryController.countBadge" },
            self,
            countBadgeValue,
            null,
        );
        errdefer self.count_badge.destroy();

        if (context_keys) |keys| {
            self.active_name_key = try keys.createKey("scmActiveRepositoryName", .{ .string = "" });
            errdefer if (self.active_name_key) |*key| key.dispose();
            self.branch_name_key = try keys.createKey("scmActiveRepositoryBranchName", .{ .string = "" });
            errdefer if (self.branch_name_key) |*key| key.dispose();
        }

        self.badge_autorun = try autorunModule.autorun(allocator, self, BadgeRun.run, null);
        errdefer self.badge_autorun.destroy();
        self.status_autorun = try autorunModule.autorun(allocator, self, StatusRun.run, null);
        errdefer self.status_autorun.destroy();
        self.context_autorun = try autorunModule.autorun(allocator, self, ContextRun.run, null);
        errdefer self.context_autorun.destroy();

        try self.setConfiguration(config);
        return self;
    }

    pub fn detachConfiguration(self: *SCMActiveRepositoryController) void {
        if (self.count_badge_reaction) |reaction| reaction.destroy();
        self.count_badge_reaction = null;
        if (self.count_badge_config) |config| config.destroy();
        self.count_badge_config = null;
        self.configuration_service = null;
    }

    /// Kept for the contribution's window-configuration hook. The badge mode
    /// is mirrored into an observable so destroying the configuration
    /// observable never happens while the badge derived still observes it.
    pub fn setConfiguration(self: *SCMActiveRepositoryController, config: ?*ConfigurationService) !void {
        self.detachConfiguration();
        self.configuration_service = config;
        if (config) |service| {
            const config_observable = try platformObservable.observableConfigValue(
                CountBadgeMode,
                self.allocator,
                service.interface(),
                "scm.countBadge",
                .all,
                null,
            );
            self.count_badge_config = config_observable;
            self.count_badge_reaction = autorunModule.autorun(self.allocator, self, ConfigRun.run, null) catch |err| {
                config_observable.destroy();
                self.count_badge_config = null;
                return err;
            };
        }
    }

    const ConfigRun = struct {
        fn run(self: *SCMActiveRepositoryController, reader: *autorunModule.AutorunReader) !void {
            const config = self.count_badge_config orelse return;
            const mode = config.observable().read(&reader.reader);
            self.count_badge_mode.set(mode, null, null);
        }
    };

    fn repositoriesValue(self: *SCMActiveRepositoryController, _: ?*scm.ISCMRepository) anyerror![]const scm.ISCMRepository {
        return self.scm_service.repositories();
    }

    fn resourceValue(_: *SCMActiveRepositoryController, _: ?void) anyerror!void {
        return {};
    }

    fn selectionValue(_: *SCMActiveRepositoryController, _: ?scm.VisibleRepositoryChange) anyerror!void {
        return {};
    }

    fn visibleRepositoriesValue(self: *SCMActiveRepositoryController, reader: *derivedModule.DerivedReader(void)) ![]const scm.ISCMRepository {
        if (self.selection_observable) |obs| {
            _ = obs.observable().read(reader);
            const entries = self.scm_view_service.visibleRepositories();
            try self.visible_entries.resize(self.allocator, entries.len);
            @memcpy(self.visible_entries.items, entries);
            return self.visible_entries.items;
        }
        _ = self.added_observable.observable().read(reader);
        _ = self.removed_observable.observable().read(reader);
        return self.scm_service.repositories();
    }

    fn countBadgeValue(self: *SCMActiveRepositoryController, reader: *derivedModule.DerivedReader(void)) !usize {
        const mode = self.count_badge_mode.observable().read(reader);
        if (mode == .off) return 0;
        const repositories = self.visible_repositories.observable().read(reader);
        _ = self.resource_signal.observable().read(reader);
        var total: usize = 0;
        if (mode == .focused) {
            if (self.scm_view_service.active_repository) |active| {
                if (active.read(reader)) |entry| total += repositoryCount(entry.repository.provider, self.resource_signal.observable(), reader);
            }
            return total;
        }
        for (repositories) |repository| {
            if (repository.provider.is_hidden) continue;
            total += repositoryCount(repository.provider, self.resource_signal.observable(), reader);
        }
        return total;
    }

    const BadgeRun = struct {
        fn run(self: *SCMActiveRepositoryController, reader: *autorunModule.AutorunReader) !void {
            const count = self.count_badge.observable().read(&reader.reader);
            if (count == self.count) return;
            if (count == 0) {
                self.activity_service.removeActivity("scm", "scm.changes");
            } else {
                const text = try std.fmt.bufPrint(&self.badge_buffer, "{d}", .{count});
                try self.activity_service.setViewContainerActivity("scm", .{ .id = "scm.changes", .badge = .{ .description = text } });
            }
            self.count = count;
        }
    };

    const StatusRun = struct {
        fn run(self: *SCMActiveRepositoryController, reader: *autorunModule.AutorunReader) !void {
            // Upstream reads statusBarCommands directly in the autorun. Even
            // equivalent command contents can belong to a new provider arena;
            // do not suppress publication based on textual equality.
            const active = if (self.scm_view_service.active_repository) |value| value.read(&reader.reader) else null;
            const repositories = self.visible_repositories.observable().read(&reader.reader);
            var visible: usize = 0;
            for (repositories) |repository| if (!repository.provider.is_hidden) {
                visible += 1;
            };
            var commands: []const scm.Command = &.{};
            if (active) |entry| {
                if (entry.repository.provider.status_bar_commands) |value| commands = value.read(&reader.reader);
            }
            try self.applyStatus(.{ .active = active, .commands = commands, .visible_count = visible });
        }
    };

    const ContextRun = struct {
        fn run(self: *SCMActiveRepositoryController, reader: *autorunModule.AutorunReader) !void {
            const active_name = self.active_name_key orelse return;
            const branch_key = self.branch_name_key orelse return;
            var repository: ?scm.ActiveRepository = null;
            if (self.scm_view_service.active_repository) |value| repository = value.read(&reader.reader);
            var name: []const u8 = "";
            var branch: []const u8 = "";
            if (repository) |entry| {
                const provider = entry.repository.provider;
                name = provider.name;
                if (provider.active_repository_name) |value| {
                    if (value.read(&reader.reader)) |active_name_value| name = active_name_value;
                }
                if (provider.history_provider) |history_observable| {
                    if (history_observable.read(&reader.reader)) |history| {
                        if (history.history_item_ref) |ref_observable| {
                            if (ref_observable.read(&reader.reader)) |ref| branch = ref.name;
                        }
                    }
                }
            }
            active_name.set(.{ .string = name });
            branch_key.set(.{ .string = branch });
        }
    };

    fn applyStatus(self: *SCMActiveRepositoryController, state: StatusState) !void {
        const active = state.active orelse {
            self.clearStatusEntries();
            self.clearProviderEntry();
            return;
        };
        const provider = active.repository.provider;

        const next = (self.status_generation + 1) % 2;
        const arena = &self.status_arenas[next];
        _ = arena.reset(.retain_capacity);
        const allocator = arena.allocator();
        const label = try repositoryLabel(provider, allocator);
        errdefer {
            self.clearStatusEntries();
            self.clearProviderEntry();
        }

        var index: usize = 0;
        while (index < state.commands.len) : (index += 1) {
            const command = state.commands[index];
            const tooltip = if (command.tooltip) |value|
                try std.fmt.allocPrint(allocator, "{s} - {s}", .{ label, value })
            else
                try allocator.dupe(u8, label);
            const name = if (try statusBarCommandGenericName(command, allocator)) |generic|
                try std.fmt.allocPrint(allocator, "Source Control {s}", .{generic})
            else
                try allocator.dupe(u8, "Source Control");
            const entry = statusbar_api.StatusbarEntry{
                .name = name,
                // Unlike upstream's immutable JS strings, provider slices
                // are borrowed. Retain them with this entry's other strings.
                .text = try allocator.dupe(u8, command.title),
                .aria_label = tooltip,
                .tooltip = tooltip,
                .command = if (command.id.len == 0) null else statusbar_api.StatusbarCommand{ .id = try allocator.dupe(u8, command.id), .json_arguments = command.arguments },
            };
            if (index < self.status_entries.items.len) {
                self.status_entries.items[index].accessor.update(entry);
            } else {
                const id = try std.fmt.allocPrint(self.allocator, "status.scm.{d}", .{index});
                errdefer self.allocator.free(id);
                const priority: statusbar.PriorityInput = if (index == 0)
                    .{ .number = 10000 }
                else
                    .{ .location = .{
                        .location = .{ .id = self.status_entries.items[index - 1].id, .priority = 10000 },
                        .alignment = .right,
                        .compact = true,
                    } };
                const accessor = try self.statusbar_service.addEntry(entry, id, .left, priority);
                errdefer accessor.dispose();
                try self.status_entries.append(.{ .accessor = accessor, .id = id });
            }
        }
        while (self.status_entries.items.len > state.commands.len) {
            const removed = self.status_entries.pop().?;
            removed.accessor.dispose();
            self.allocator.free(removed.id);
        }
        try self.updateProviderEntry(active, label, allocator, state.visible_count);
        self.status_generation = next;
    }

    fn updateProviderEntry(
        self: *SCMActiveRepositoryController,
        active: scm.ActiveRepository,
        label: []const u8,
        allocator: std.mem.Allocator,
        visible_count: usize,
    ) !void {
        if (visible_count <= 1) {
            self.clearProviderEntry();
            return;
        }
        const provider = active.repository.provider;
        const icon = if (active.pinned) icon_repo_pinned else icon_repo;
        const text = try std.fmt.allocPrint(allocator, "{s} {s}", .{ icon, provider.name });
        const entry = statusbar_api.StatusbarEntry{
            .name = "Source Control Provider",
            .text = text,
            .aria_label = label,
            .tooltip = label,
            .command = .{ .id = "scm.setActiveProvider" },
        };
        if (self.provider_entry) |accessor| {
            accessor.update(entry);
        } else {
            self.provider_entry = try self.statusbar_service.addEntry(entry, "status.scm.provider", .left, .{ .location = .{
                .location = .{ .id = "status.scm.0", .priority = 10000 },
                .alignment = .left,
                .compact = true,
            } });
        }
    }

    fn clearProviderEntry(self: *SCMActiveRepositoryController) void {
        if (self.provider_entry) |accessor| accessor.dispose();
        self.provider_entry = null;
    }

    fn clearStatusEntries(self: *SCMActiveRepositoryController) void {
        for (self.status_entries.items) |entry| {
            entry.accessor.dispose();
            self.allocator.free(entry.id);
        }
        self.status_entries.clearRetainingCapacity();
        for (&self.status_arenas) |*arena| _ = arena.reset(.retain_capacity);
    }

    pub fn destroy(self: *SCMActiveRepositoryController) void {
        self.context_autorun.destroy();
        self.status_autorun.destroy();
        self.badge_autorun.destroy();
        if (self.active_name_key) |*key| key.dispose();
        if (self.branch_name_key) |*key| key.dispose();
        self.detachConfiguration();
        self.count_badge_mode.destroy();
        self.count_badge.destroy();
        self.resource_signal.destroy();
        self.visible_repositories.destroy();
        self.visible_entries.deinit(self.allocator);
        if (self.selection_observable) |obs| obs.destroy();
        self.removed_observable.destroy();
        self.added_observable.destroy();
        self.clearStatusEntries();
        self.clearProviderEntry();
        if (self.count != 0) self.activity_service.removeActivity("scm", "scm.changes");
        self.status_entries.deinit();
        for (&self.status_arenas) |*arena| arena.deinit();
        self.allocator.destroy(self);
    }
};

fn repositoryCount(
    provider: *scm.ISCMProvider,
    resource_signal: Observable(void),
    reader: anytype,
) usize {
    if (provider.count) |count| {
        if (count.read(reader)) |value| return value;
    }
    _ = resource_signal.read(reader);
    return getRepositoryResourceCount(provider.*);
}

/// Upstream getRepositoryLabel: `<basename> (<provider label>)` when the
/// provider has a root, otherwise the provider label.
fn repositoryLabel(provider: *scm.ISCMProvider, allocator: std.mem.Allocator) ![]const u8 {
    if (provider.root_path) |root| {
        const trimmed = std.mem.trimEnd(u8, root, "/\\");
        const base = std.fs.path.basename(trimmed);
        if (base.len > 0) return std.fmt.allocPrint(allocator, "{s} ({s})", .{ base, provider.label });
    }
    return allocator.dupe(u8, provider.label);
}

/// Upstream getStatusBarCommandGenericName. Only a string first argument can
/// supply a generic name; git's status-bar commands pass a source-control
/// handle (absent in the terminal contract), so they use "Source Control".
fn statusBarCommandGenericName(
    command: @import("../../../../editor/common/languages.zig").Command,
    allocator: std.mem.Allocator,
) !?[]const u8 {
    const arguments = command.arguments orelse return null;
    const first: ?[]const u8 = switch (arguments) {
        .string => |value| value,
        .array => |array| if (array.items.len > 0 and array.items[0] == .string) array.items[0].string else null,
        else => null,
    };
    var generic = first orelse return null;
    if (std.mem.lastIndexOfScalar(u8, generic, '/')) |index| generic = generic[0..index];
    if (std.mem.startsWith(u8, generic, "git.")) generic = generic["git.".len..] else if (std.mem.startsWith(u8, generic, "remoteHub.")) generic = generic["remoteHub.".len..];
    generic = std.mem.trim(u8, generic, " \t\r\n");
    if (generic.len == 0) return null;
    const result = try allocator.dupe(u8, generic);
    result[0] = std.ascii.toUpper(result[0]);
    return result;
}

/// Port of getRepositoryResourceCount from SCM's browser/util.ts.
fn getRepositoryResourceCount(provider: scm.ISCMProvider) usize {
    var count: usize = 0;
    for (provider.groups()) |group| count += group.resources().len;
    return count;
}
