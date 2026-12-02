// Port of the count-badge and status-bar portions of SCMActiveRepositoryController from
// src/vs/workbench/contrib/scm/browser/activity.ts. The active-repository,
// resource and provider-metadata events replace upstream observables. Title
// variables and explicit repository visibility selection still need their
// service contracts.
//
// Status-bar entries are reconciled in place (`status.scm.0`, `status.scm.1`,
// ...) instead of being re-added on every observable run, so focus and the
// compact location chain survive text updates. The multi-repository provider
// entry (`status.scm.provider` / `scm.setActiveProvider`) is ported with
// terminal glyphs in place of the repository ThemeIcons.
const std = @import("std");
const scm = @import("../common/scm.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;
const statusbar = @import("../../../browser/parts/statusbar/statusbarPart.zig");
const statusbar_api = @import("../../../services/statusbar/browser/statusbar.zig");
const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
const event = @import("../../../../base/common/event.zig");

const StatusEntry = struct {
    accessor: statusbar.EntryAccessor,
    id: []u8,
};

/// Terminal glyphs for upstream `Codicon.repo` and `Codicon.repoPinned`. The
/// terminal provider contract has no ThemeIcon, so `getSCMRepositoryIcon`
/// always takes the generic-repository branch and only the pinned state
/// changes the glyph.
const glyph_repo = "\u{25A3}";
const glyph_repo_pinned = "\u{25A3}*";

pub const SCMActiveRepositoryController = struct {
    allocator: std.mem.Allocator,
    scm_service: scm.ISCMService,
    scm_view_service: scm.ISCMViewService,
    activity_service: *ActivityService,
    statusbar_service: *statusbar.StatusbarService,
    status_entries: std.array_list.Managed(StatusEntry),
    /// Upstream `status.scm.provider` entry (multi-repository chooser).
    provider_entry: ?statusbar.EntryAccessor = null,
    /// Two string generations keep already-published entry text/tooltips valid
    /// until the next successful update.
    status_arenas: [2]std.heap.ArenaAllocator,
    status_generation: usize = 0,
    provider_listener: ?event.SignalSubscription = null,
    active_provider: ?*scm.ISCMProvider = null,
    subscriptions: [4]?event.SignalSubscription = @splat(null),
    configuration_service: ?*ConfigurationService = null,
    configuration_listener: ?usize = null,
    count: usize = 0,
    badge_buffer: [32]u8 = undefined,

    pub fn create(allocator: std.mem.Allocator, service: scm.ISCMService, views: scm.ISCMViewService, resource_events: *event.Emitter(void), activity_service: *ActivityService, statusbar_service: *statusbar.StatusbarService, config: ?*ConfigurationService) !*SCMActiveRepositoryController {
        const self = try allocator.create(SCMActiveRepositoryController);
        self.* = .{
            .allocator = allocator,
            .scm_service = service,
            .scm_view_service = views,
            .activity_service = activity_service,
            .statusbar_service = statusbar_service,
            .status_entries = std.array_list.Managed(StatusEntry).init(allocator),
            .status_arenas = .{ std.heap.ArenaAllocator.init(allocator), std.heap.ArenaAllocator.init(allocator) },
        };
        errdefer self.destroy();
        self.subscriptions[0] = try resource_events.listenDisposable(self, onDidChangeResources);
        self.subscriptions[1] = try views.on_did_change_active_repository.listenDisposable(self, onActiveRepositoryChanged);
        self.subscriptions[2] = try service.on_did_add_repository.listenDisposable(self, onRepositoriesChanged);
        self.subscriptions[3] = try service.on_did_remove_repository.listenDisposable(self, onRepositoriesChanged);
        try self.followActiveProvider();
        try self.setConfiguration(config);
        try self.updateStatusBar();
        return self;
    }

    pub fn detachConfiguration(self: *SCMActiveRepositoryController) void {
        if (self.configuration_listener) |listener| self.configuration_service.?.unlistenConfigurationChange(listener);
        self.configuration_listener = null;
        self.configuration_service = null;
    }

    pub fn setConfiguration(self: *SCMActiveRepositoryController, config: ?*ConfigurationService) !void {
        self.detachConfiguration();
        self.configuration_service = config;
        if (config) |service| self.configuration_listener = try service.listenConfigurationChange(self, onDidChangeConfiguration);
        try self.updateActivityCountBadge();
    }

    fn onDidChangeResources(_: void, self: *SCMActiveRepositoryController) !void {
        try self.updateActivityCountBadge();
        try self.updateStatusBar();
    }

    fn onActiveRepositoryChanged(_: ?scm.ActiveRepository, self: *SCMActiveRepositoryController) !void {
        try self.followActiveProvider();
        try self.updateStatusBar();
    }

    fn onRepositoriesChanged(_: *scm.ISCMRepository, self: *SCMActiveRepositoryController) !void {
        try self.followActiveProvider();
        try self.updateActivityCountBadge();
        try self.updateStatusBar();
    }

    fn onProviderChanged(_: void, self: *SCMActiveRepositoryController) !void {
        try self.updateStatusBar();
    }

    fn onDidChangeConfiguration(change: configuration.Change, self: *SCMActiveRepositoryController) !void {
        if (configuration.affectsConfiguration(change, "scm.countBadge")) try self.updateActivityCountBadge();
    }

    /// Follow the active provider's metadata event (the port's replacement for
    /// the upstream `statusBarCommands` observable).
    fn followActiveProvider(self: *SCMActiveRepositoryController) !void {
        const next: ?*scm.ISCMProvider = if (self.scm_view_service.activeRepository()) |active| active.repository.provider else null;
        if (next == self.active_provider) return;
        if (self.provider_listener) |listener| listener.dispose();
        self.provider_listener = null;
        self.active_provider = next;
        if (next) |provider| {
            if (provider.on_did_change) |emitter| self.provider_listener = try emitter.listenDisposable(self, onProviderChanged);
        }
    }

    fn updateActivityCountBadge(self: *SCMActiveRepositoryController) !void {
        const mode = if (self.configuration_service) |config| config.interface().getString("scm.countBadge") orelse "all" else "all";
        var count: usize = 0;
        if (std.mem.eql(u8, mode, "focused")) {
            if (self.scm_view_service.activeRepository()) |active| {
                const provider = active.repository.provider;
                count = provider.count orelse getRepositoryResourceCount(provider.*);
            }
        } else if (std.mem.eql(u8, mode, "all")) {
            for (self.scm_service.repositories()) |repository| {
                const provider = repository.provider;
                if (provider.is_hidden) continue;
                count += provider.count orelse getRepositoryResourceCount(provider.*);
            }
        }
        if (count == self.count) return;
        if (count == 0) {
            self.activity_service.removeActivity("scm", "scm.changes");
        } else {
            // NumberBadge is adapted to the terminal activity description.
            const text = try std.fmt.bufPrint(&self.badge_buffer, "{d}", .{count});
            try self.activity_service.setViewContainerActivity("scm", .{ .id = "scm.changes", .badge = .{ .description = text } });
        }
        self.count = count;
    }

    /// Port of SCMActiveRepositoryController._updateStatusBar. Commands are
    /// published by the provider (`ISCMProvider.status_bar_commands`) and the
    /// active provider's metadata event drives this reconciliation.
    fn updateStatusBar(self: *SCMActiveRepositoryController) !void {
        const active = self.scm_view_service.activeRepository() orelse {
            self.clearStatusEntries();
            self.clearProviderEntry();
            return;
        };
        const provider = active.repository.provider;
        const commands = provider.status_bar_commands;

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
        while (index < commands.len) : (index += 1) {
            const command = commands[index];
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
                .text = command.title,
                .aria_label = tooltip,
                .tooltip = tooltip,
                .command = if (command.id.len == 0) null else statusbar_api.StatusbarCommand{ .id = command.id },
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
        while (self.status_entries.items.len > commands.len) {
            const removed = self.status_entries.pop().?;
            removed.accessor.dispose();
            self.allocator.free(removed.id);
        }
        try self.updateProviderEntry(active, label, allocator);
        self.status_generation = next;
    }

    /// Port of the source-control provider entry in `_updateStatusBar`: shown
    /// only when more than one repository is visible, next to `status.scm.0`.
    fn updateProviderEntry(
        self: *SCMActiveRepositoryController,
        active: scm.ActiveRepository,
        label: []const u8,
        allocator: std.mem.Allocator,
    ) !void {
        var visible: usize = 0;
        for (self.scm_service.repositories()) |repository| {
            if (!repository.provider.is_hidden) visible += 1;
        }
        if (visible <= 1) {
            self.clearProviderEntry();
            return;
        }
        const provider = active.repository.provider;
        const icon = if (active.pinned) glyph_repo_pinned else glyph_repo;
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
        self.detachConfiguration();
        self.clearStatusEntries();
        self.clearProviderEntry();
        if (self.provider_listener) |listener| listener.dispose();
        self.provider_listener = null;
        self.active_provider = null;
        for (self.subscriptions) |subscription| if (subscription) |value| value.dispose();
        if (self.count != 0) self.activity_service.removeActivity("scm", "scm.changes");
        self.status_entries.deinit();
        for (&self.status_arenas) |*arena| arena.deinit();
        self.allocator.destroy(self);
    }
};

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
fn statusBarCommandGenericName(command: @import("../../../../editor/common/languages.zig").Command, allocator: std.mem.Allocator) !?[]const u8 {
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
