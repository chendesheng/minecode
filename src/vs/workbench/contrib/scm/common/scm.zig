// Port of `src/vs/workbench/contrib/scm/common/scm.ts`.
//
// Terminal adaptations:
// - Resource identity in SCM rows uses local filesystem paths (`[]const u8`);
//   virtual revision URIs for comparison inputs use the shared file service.
// - `Event` fields become emitters reachable through accessors. Provider
//   properties that are `IObservable` upstream (count, context value, active
//   repository name, status-bar commands, history provider) are observable
//   handles owned by the provider.
// - Artifacts, input validation/history, repository-list visibility/sorting
//   and working sets are not ported. The history provider and active-repository
//   view service drive the Graph and active-repository status.
const std = @import("std");

const languages = @import("../../../../editor/common/languages.zig");
const language_selector = @import("../../../../editor/common/languageSelector.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const observable = @import("../../../../base/common/observable.zig");
const history = @import("./history.zig");

pub const Command = languages.Command;
pub const ActionButton = struct {
    command: Command,
    enabled: bool,
    secondary: []const []const Command,
};
pub const Selector = language_selector.Selector;

pub const VIEWLET_ID = "workbench.view.scm";
pub const VIEW_PANE_ID = "workbench.scm";
pub const REPOSITORIES_VIEW_PANE_ID = "workbench.scm.repositories";

pub const ViewMode = enum { list, tree };

pub const ISCMResourceDecorations = struct {
    /// File-decoration tooltip. The Git provider stores the upstream status
    /// text here (`Modified`, `Index Added`, `Conflict: Both Modified`, ...);
    /// the SCM view uses it for the `scm.defaultViewSortKey=status` ordering.
    /// Terminal rows have no hover, so the text is not painted directly.
    tooltip: ?[]const u8 = null,
    strike_through: bool = false,
    faded: bool = false,
    /// Terminal projection of the Git extension's file decoration
    /// (`FileDecoration.letter`). The workbench has no general file
    /// decoration service, so the SCM provider carries the badge letter the
    /// resource row paints.
    letter: ?[]const u8 = null,
    /// Theme color of the badge letter (for Git
    /// `gitDecoration.modifiedResourceForeground`, ...).
    color: ?[]const u8 = null,
};

/// A changed resource in a resource group. The terminal resource rows paint the
/// relative path and open the diff through `open`.
pub const ResourceAction = enum { open_file, open_change, discard, stage, unstage };

pub const ISCMResource = struct {
    context: *anyopaque,
    resource_group: *ISCMResourceGroup,
    source_path: []const u8,
    decorations: ISCMResourceDecorations = .{},
    context_value: ?[]const u8 = null,
    command: ?Command = null,
    /// Encoded resource URIs (including virtual Git snapshots).
    multi_diff_original_uri: ?[]const u8 = null,
    multi_diff_modified_uri: ?[]const u8 = null,
    execute_command_fn: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    open_fn: ?*const fn (context: *anyopaque, preserve_focus: bool) anyerror!void = null,

    pub fn open(self: ISCMResource, preserve_focus: bool) !void {
        const function = self.open_fn orelse return;
        return function(self.context, preserve_focus);
    }
};

pub const ISCMResourceGroup = struct {
    context: *anyopaque,
    id: []const u8,
    provider: *ISCMProvider,
    label: []const u8,
    context_value: ?[]const u8 = null,
    hide_when_empty: bool = false,
    multi_diff_editor_enable_view_changes: bool = false,
    resources_fn: *const fn (context: *anyopaque) []const ISCMResource,
    on_did_change_resources: *Emitter(void),
    on_did_change: *Emitter(void),

    pub fn resources(self: ISCMResourceGroup) []const ISCMResource {
        return self.resources_fn(self.context);
    }
};

/// A terminal SCM provider (for Git: groups, resources and counts).
pub const ISCMProvider = struct {
    context: *anyopaque,
    id: []const u8,
    parent_id: ?[]const u8 = null,
    provider_id: []const u8,
    label: []const u8,
    name: []const u8,
    root_path: ?[]const u8 = null,
    is_hidden: bool = false,
    /// Upstream `count` observable. Null when the provider does not supply a
    /// count and consumers fall back to the resource count.
    count: ?observable.Observable(?usize) = null,
    /// Upstream `activeRepositoryName` observable.
    active_repository_name: ?observable.Observable(?[]const u8) = null,
    /// Upstream `contextValue` observable.
    context_value: ?observable.Observable(?[]const u8) = null,
    /// Short terminal detail for the repository row (for Git, the branch name).
    detail: ?[]const u8 = null,
    /// Upstream `statusBarCommands` observable.
    status_bar_commands: ?observable.Observable([]const Command) = null,
    // Terminal projection of the extension SourceControl input box and
    // actionButton properties. The native provider owns the borrowed text.
    input_box_visible: ?bool = null,
    input_box_placeholder: ?[]const u8 = null,
    action_button: ?observable.Observable(?*const ActionButton) = null,
    accept_input_command: ?Command = null,
    execute_command: ?*const fn (*anyopaque, Command) anyerror!void = null,
    refresh_fn: ?*const fn (*anyopaque) void = null,
    fresh_repository: bool = false,
    on_did_change: ?*Emitter(void) = null,
    /// Upstream `historyProvider` observable. Null when the provider does not
    /// expose this property at all.
    history_provider: ?observable.Observable(?*history.ISCMHistoryProvider) = null,
    groups_fn: *const fn (context: *anyopaque) []const *ISCMResourceGroup,
    on_did_change_resource_groups: *Emitter(void),
    on_did_change_resources: *Emitter(void),
    dispose_fn: ?*const fn (context: *anyopaque) void = null,

    /// Terminal provider capability for manual refresh. Extension-host
    /// providers without a native callback retain their contributed actions.
    pub fn refresh(self: *const ISCMProvider) void {
        if (self.refresh_fn) |run| run(self.context);
    }

    pub fn groups(self: ISCMProvider) []const *ISCMResourceGroup {
        return self.groups_fn(self.context);
    }

    /// Current count, or null when the provider/observable supplies none.
    pub fn countValue(self: ISCMProvider) ?usize {
        return if (self.count) |value| value.get() else null;
    }

    /// Current active-repository name, or null when unset.
    pub fn activeRepositoryName(self: ISCMProvider) ?[]const u8 {
        return if (self.active_repository_name) |value| value.get() else null;
    }

    /// Current provider context value, or null when unset.
    pub fn contextValue(self: ISCMProvider) ?[]const u8 {
        return if (self.context_value) |value| value.get() else null;
    }

    /// Current status-bar commands.
    pub fn statusBarCommands(self: ISCMProvider) []const Command {
        return if (self.status_bar_commands) |value| value.get() else &.{};
    }

    /// Current history provider, or null when the provider supplies none.
    pub fn historyProvider(self: ISCMProvider) ?*history.ISCMHistoryProvider {
        return if (self.history_provider) |value| value.get() else null;
    }

    pub fn dispose(self: ISCMProvider) void {
        if (self.dispose_fn) |function| function(self.context);
    }
};

/// Terminal port of `ISCMInput`. The input text, placeholder, enablement and
/// visibility are plain fields refreshed through accessors; the history,
/// validation and focus events of the browser input are not ported.
pub const ISCMInput = struct {
    context: *anyopaque,
    value_fn: *const fn (context: *anyopaque) []const u8,
    set_value_fn: *const fn (context: *anyopaque, value: []const u8, from_keyboard: bool) void,
    placeholder_fn: *const fn (context: *anyopaque) []const u8,
    set_placeholder_fn: *const fn (context: *anyopaque, placeholder: []const u8) void,
    enabled_fn: *const fn (context: *anyopaque) bool,
    set_enabled_fn: *const fn (context: *anyopaque, enabled: bool) void,
    visible_fn: *const fn (context: *anyopaque) bool,
    set_visible_fn: *const fn (context: *anyopaque, visible: bool) void,
    on_did_change: *Emitter(void),

    on_did_change_visibility: ?*Emitter(bool) = null,

    pub fn value(self: ISCMInput) []const u8 {
        return self.value_fn(self.context);
    }

    pub fn setValue(self: ISCMInput, new_value: []const u8, from_keyboard: bool) void {
        self.set_value_fn(self.context, new_value, from_keyboard);
    }

    pub fn placeholder(self: ISCMInput) []const u8 {
        return self.placeholder_fn(self.context);
    }

    pub fn setPlaceholder(self: ISCMInput, new_placeholder: []const u8) void {
        self.set_placeholder_fn(self.context, new_placeholder);
    }

    pub fn enabled(self: ISCMInput) bool {
        return self.enabled_fn(self.context);
    }

    pub fn setEnabled(self: ISCMInput, is_enabled: bool) void {
        self.set_enabled_fn(self.context, is_enabled);
    }

    pub fn visible(self: ISCMInput) bool {
        return self.visible_fn(self.context);
    }

    pub fn setVisible(self: ISCMInput, is_visible: bool) void {
        self.set_visible_fn(self.context, is_visible);
    }
};

pub const ISCMRepository = struct {
    context: *anyopaque,
    id: []const u8,
    provider: *ISCMProvider,
    input: ISCMInput,
    dispose_fn: *const fn (context: *anyopaque) void,

    pub fn dispose(self: ISCMRepository) void {
        self.dispose_fn(self.context);
    }
};

pub const ActiveRepository = struct {
    repository: *ISCMRepository,
    pinned: bool,
};

/// Observable active-repository and focus portions of upstream ISCMViewService.
/// The native implementation delivers the corresponding change events.
pub const VisibleRepositoryChange = struct {
    added: []const *ISCMRepository = &.{},
    removed: []const *ISCMRepository = &.{},
};

pub const ISCMViewService = struct {
    repositories_fn: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]const *ISCMRepository = null,
    visible_repositories_fn: ?*const fn (*anyopaque) []const ISCMRepository = null,
    on_did_change_visible_repositories: ?*Emitter(VisibleRepositoryChange) = null,

    context: *anyopaque,
    /// Upstream `activeRepository` observable.
    active_repository: ?observable.Observable(?ActiveRepository) = null,
    focused_repository_fn: *const fn (*anyopaque) ?*ISCMRepository,
    focus_fn: *const fn (*anyopaque, *ISCMRepository) void,
    pin_active_repository_fn: *const fn (*anyopaque, ?*ISCMRepository) void,
    /// Port-only host adapter; portable consumers read `active_repository`.
    on_did_change_active_repository: *Emitter(?ActiveRepository),
    on_did_focus_repository: *Emitter(?*ISCMRepository),

    /// Caller owns the array. Entries borrow the current SCM registration.
    /// Includes unselected repositories, unlike visibleRepositories.
    pub fn repositories(self: ISCMViewService, allocator: std.mem.Allocator) ![]const *ISCMRepository {
        const get = self.repositories_fn orelse return &.{};
        return get(self.context, allocator);
    }

    pub fn visibleRepositories(self: ISCMViewService) []const ISCMRepository {
        const get = self.visible_repositories_fn orelse return &.{};
        return get(self.context);
    }

    pub fn activeRepository(self: ISCMViewService) ?ActiveRepository {
        return if (self.active_repository) |value| value.get() else null;
    }

    pub fn focusedRepository(self: ISCMViewService) ?*ISCMRepository {
        return self.focused_repository_fn(self.context);
    }

    pub fn focus(self: ISCMViewService, repository: *ISCMRepository) void {
        self.focus_fn(self.context, repository);
    }

    pub fn pinActiveRepository(self: ISCMViewService, repository: ?*ISCMRepository) void {
        self.pin_active_repository_fn(self.context, repository);
    }
};

pub const scm_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(ISCMService, "scmService");
pub const scm_view_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(ISCMViewService, "scmView");

/// Terminal port of `ISCMService`. `get_repository_by_path_fn` performs the
/// upstream longest-root match for local filesystem paths.
pub const ISCMService = struct {
    context: *anyopaque,
    repositories_fn: *const fn (context: *anyopaque) []const ISCMRepository,
    repository_count_fn: *const fn (context: *anyopaque) usize,
    register_scm_provider_fn: *const fn (context: *anyopaque, provider: *ISCMProvider) anyerror!*ISCMRepository,
    get_repository_by_id_fn: *const fn (context: *anyopaque, id: []const u8) ?*ISCMRepository,
    get_repository_by_path_fn: *const fn (context: *anyopaque, path: []const u8) ?*ISCMRepository,
    on_did_add_repository: *Emitter(*ISCMRepository),
    on_did_remove_repository: *Emitter(*ISCMRepository),

    pub fn repositories(self: ISCMService) []const ISCMRepository {
        return self.repositories_fn(self.context);
    }

    pub fn repositoryCount(self: ISCMService) usize {
        return self.repository_count_fn(self.context);
    }

    pub fn registerSCMProvider(self: ISCMService, provider: *ISCMProvider) !*ISCMRepository {
        return self.register_scm_provider_fn(self.context, provider);
    }

    pub fn getRepository(self: ISCMService, id: []const u8) ?*ISCMRepository {
        return self.get_repository_by_id_fn(self.context, id);
    }

    pub fn getRepositoryByPath(self: ISCMService, path: []const u8) ?*ISCMRepository {
        return self.get_repository_by_path_fn(self.context, path);
    }
};
