// Port of the workspace-aware configuration service in
// `src/vs/workbench/services/configuration/browser/configurationService.ts`.
//
// The terminal uses ordered JSONC settings paths in place of a browser
// profile. Replacing them keeps the service and registry alive and reports
// changed keys through the same model comparison as a settings reload.
// Folder settings override workspace, user and default values. The port
// does not implement application, remote or policy configuration layers.
//
// Async terminal adaptation: `readSources` reads the raw settings files and is
// safe on a worker thread; `applySources` parses/merges/commits and fires
// `onDidChangeConfiguration` on the TUI thread. `SettingsWatcher` uses this
// split for file-watcher reloads, while startup and tests keep the synchronous
// `reload`.

const std = @import("std");
const workspace_config = @import("../common/configuration.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const configurationModels = @import("../../../../platform/configuration/common/configurationModels.zig");
const registry_mod = @import("../../../../platform/configuration/common/configurationRegistry.zig");
const jsonEditing = @import("../common/jsonEditing.zig");
const workspace_context = @import("../../workspaces/common/workspaceContextService.zig");
const event = @import("../../../../base/common/event.zig");

const ConfigurationModel = configurationModels.ConfigurationModel;
const ConfigurationRegistry = registry_mod.ConfigurationRegistry;
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const Emitter = event.Emitter;

pub const max_settings_file_size: usize = 10 * 1024 * 1024;

pub const Value = configuration.Value;
pub const Overrides = configuration.Overrides;
pub const Change = configuration.Change;

pub const Options = struct {
    /// A window-owned registry outlives replacement configuration models.
    /// When supplied, its defaults and extension registrations are already
    /// initialized by the caller; the service borrows it.
    registry: ?*ConfigurationRegistry = null,
    /// Absolute paths to the user settings files, in precedence order (later
    /// files override earlier ones). The first layer is typically the VS Code
    /// profile's `User/settings.json`, the last the terminal's own file. When
    /// empty only defaults and workspace/folder settings are read.
    user_settings_paths: []const []const u8 = &.{},
    /// Additional JSON default fragments registered by the composition root
    /// after the generic terminal defaults (later defaults win).
    defaults_json: []const []const u8 = &.{},
    register_configuration: ?*const fn (*ConfigurationRegistry) anyerror!void = null,
    /// Optional hook run after `defaults_json` and before the initial `load()`,
    /// so declarative extension defaults are folded into the first model build.
    extra_register_context: ?*const anyopaque = null,
    extra_register: ?*const fn (*const anyopaque, *ConfigurationRegistry) anyerror!void = null,
};

pub const ConfigurationService = struct {
    allocator: Allocator,
    io: Io,
    workspace: *WorkspaceContextService,
    /// Owned copies of `Options.user_settings_paths`.
    user_settings_paths: []const []u8,

    registry: *ConfigurationRegistry,
    owns_registry: bool,
    defaults: ConfigurationModel,
    user: ConfigurationModel,
    workspace_model: ConfigurationModel,
    scratch: std.heap.ArenaAllocator,
    folders: std.StringHashMap(*ConfigurationModel),
    /// Consolidated non-workspace scopes, used by machine-scoped and
    /// restricted settings just as the workspace/folder base models are.
    user_consolidated: ConfigurationModel,
    workspace_consolidated: ConfigurationModel,
    folder_consolidated: std.StringHashMap(*ConfigurationModel),

    change_emitter: Emitter(configuration.Change),
    window: ?*dispatch.Queue = null,
    updates: std.ArrayList(*UpdateRequest) = .empty,
    update_group: Io.Group = .init,
    stopping_updates: bool = false,
    settings_watcher: ?*SettingsWatcher = null,
    /// When false, workspace/folder values for restricted settings are ignored.
    trusted: bool = true,

    pub fn init(
        allocator: Allocator,
        io: Io,
        workspace: *WorkspaceContextService,
        options: Options,
    ) !*ConfigurationService {
        const self = try allocator.create(ConfigurationService);
        var initialized = false;
        errdefer if (!initialized) allocator.destroy(self);

        const registry = options.registry orelse try ConfigurationRegistry.init(allocator);
        errdefer if (!initialized and options.registry == null) registry.deinit();
        if (options.registry == null) {
            if (options.register_configuration) |register| try register(registry);
            try registry.registerDefaultsJson(registry_mod.tui_defaults_json);
            for (options.defaults_json) |defaults| {
                try registry.registerDefaultsJson(defaults);
            }
            if (options.extra_register) |register| {
                if (options.extra_register_context) |ctx| try register(ctx, registry);
            }
        }

        self.* = .{
            .allocator = allocator,
            .io = io,
            .workspace = workspace,
            .user_settings_paths = &.{},
            .registry = registry,
            .owns_registry = options.registry == null,
            .defaults = try ConfigurationModel.initEmpty(allocator),
            .user = try ConfigurationModel.initEmpty(allocator),
            .workspace_model = try ConfigurationModel.initEmpty(allocator),
            .scratch = std.heap.ArenaAllocator.init(allocator),
            .folders = std.StringHashMap(*ConfigurationModel).init(allocator),
            .user_consolidated = try ConfigurationModel.initEmpty(allocator),
            .workspace_consolidated = try ConfigurationModel.initEmpty(allocator),
            .folder_consolidated = std.StringHashMap(*ConfigurationModel).init(allocator),
            .change_emitter = Emitter(configuration.Change).init(allocator),
        };
        initialized = true;
        errdefer self.deinit();

        // Own the path list before the fallible load. The helper's errdefers
        // only cover the allocation itself; once committed, `deinit` owns it.
        self.user_settings_paths = try dupePaths(allocator, options.user_settings_paths);

        try self.load();
        return self;
    }

    pub fn deinit(self: *ConfigurationService) void {
        self.stopWatching();
        self.cancelUpdates();
        self.updates.deinit(self.allocator);
        self.scratch.deinit();
        self.change_emitter.deinit();
        deinitFolderModels(self.allocator, &self.folder_consolidated);
        deinitFolderModels(self.allocator, &self.folders);
        self.user_consolidated.deinit();
        self.workspace_consolidated.deinit();
        self.workspace_model.deinit();
        self.user.deinit();
        self.defaults.deinit();
        if (self.owns_registry) self.registry.deinit();
        freePaths(self.allocator, self.user_settings_paths);
        self.allocator.destroy(self);
    }

    pub fn attachWindow(self: *ConfigurationService, window: *dispatch.Queue) void {
        self.window = window;
    }

    pub fn watchSettings(self: *ConfigurationService, service: files.IFileService, async_io: Io) !void {
        const window = self.window orelse return error.WindowUnavailable;
        const watcher = try SettingsWatcher.init(self.allocator, self.io, self, service, window);
        watcher.setAsyncIo(async_io);
        self.stopWatching();
        self.settings_watcher = watcher;
    }

    pub fn stopWatching(self: *ConfigurationService) void {
        if (self.settings_watcher) |watcher| watcher.deinit();
        self.settings_watcher = null;
    }

    pub fn cancelReload(self: *ConfigurationService) void {
        if (self.settings_watcher) |watcher| {
            watcher.reload_timer.schedule(null);
            watcher.cancelReload();
        }
    }

    pub fn cancelUpdates(self: *ConfigurationService) void {
        self.stopping_updates = true;
        if (self.window) |window| self.update_group.cancel(window.io);
    }

    const UpdateRequest = struct {
        owner: *ConfigurationService,
        arena: std.heap.ArenaAllocator,
        key: []const u8,
        value: ?Value,
        overrides: configuration.Overrides,
        target: ?configuration.ConfigurationTarget,
        listener: ?configuration.UpdateListener,

        fn detach(self: *UpdateRequest) void {
            self.listener = null;
        }

        fn finish(self: *UpdateRequest, result: anyerror!void) void {
            const owner = self.owner;
            const listener = self.listener;
            self.arena.deinit();
            owner.allocator.destroy(self);
            if (listener) |done| done.complete(done.context, result) else result catch |err| {
                if (err != error.Canceled) std.log.warn("Configuration update failed: {s}", .{@errorName(err)});
            };
        }
    };

    fn requestUpdate(context: *anyopaque, key: []const u8, value: ?Value, overrides: configuration.Overrides, target: ?configuration.ConfigurationTarget, listener: ?configuration.UpdateListener) !?@import("../../../../base/common/lifecycle.zig").IDisposable {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        const window = self.window orelse {
            const result = self.updateResourceValue(key, value, overrides, target);
            if (listener) |done| done.complete(done.context, result) else try result;
            return null;
        };
        if (self.stopping_updates) return error.Canceled;
        if ((target == .USER or target == .USER_LOCAL) and self.user_settings_paths.len == 0) return error.NoWritableUserSettings;
        const job = try self.allocator.create(UpdateRequest);
        errdefer self.allocator.destroy(job);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var saved = overrides;
        if (overrides.resource) |resource| saved.resource = try a.dupe(u8, resource);
        if (overrides.override_identifier) |identifier| saved.override_identifier = try a.dupe(u8, identifier);
        const owned_value: ?Value = if (value) |entry| try cloneValue(a, entry) else null;
        job.* = .{ .owner = self, .key = try a.dupe(u8, key), .value = owned_value, .overrides = saved, .target = target, .listener = listener, .arena = arena };
        try self.updates.append(self.allocator, job);
        errdefer _ = self.updates.pop();
        if (self.update_group.token.load(.acquire) == null)
            try self.update_group.concurrent(window.io, runUpdates, .{self});
        return if (listener != null) @import("../../../../base/common/lifecycle.zig").IDisposable.from(UpdateRequest, job, UpdateRequest.detach) else null;
    }

    fn cloneValue(a: Allocator, value: Value) !Value {
        // Serialize to the request arena so no borrowed setting tree survives
        // the RPC decoder or command invocation.
        var out: Io.Writer.Allocating = .init(a);
        try std.json.Stringify.value(value, .{}, &out.writer);
        return std.json.parseFromSliceLeaky(Value, a, out.written(), .{ .allocate = .alloc_always });
    }

    fn runUpdates(self: *ConfigurationService) void {
        const io = self.window.?.io;
        while (self.updates.items.len != 0) {
            const job = self.updates.orderedRemove(0);
            if (self.stopping_updates) {
                job.finish(error.Canceled);
                continue;
            }
            // As in ConfigurationEditing's queue, a started write is allowed
            // to finish with its model change before shutdown joins the job.
            const previous = io.swapCancelProtection(.blocked);
            const result = self.updateResourceValue(job.key, job.value, job.overrides, job.target);
            _ = io.swapCancelProtection(previous);
            job.finish(result);
        }
    }

    /// Mirrors onUserDataProfileChanged. Join work using the old file
    /// paths, then replace the settings model while retaining subscribers.
    pub fn onUserDataProfileChanged(self: *ConfigurationService, paths: []const []const u8) !void {
        if (self.stopping_updates) return error.Canceled;
        const next = try dupePaths(self.allocator, paths);
        errdefer freePaths(self.allocator, next);
        self.joinSourceOperations();
        const previous = self.user_settings_paths;
        self.user_settings_paths = next;
        errdefer self.user_settings_paths = previous;
        try self.loadConfiguration(.WORKSPACE);
        freePaths(self.allocator, previous);
        self.refreshWatches();
    }

    /// The old workspace owns the keys of the current folder models. Keep
    /// it alive until the new models commit, including on read failure.
    /// The caller publishes folder events after the new scopes are visible.
    pub fn updateWorkspaceAndInitializeConfiguration(self: *ConfigurationService, replacement: *WorkspaceContextService) !void {
        if (self.stopping_updates) return error.Canceled;
        self.joinSourceOperations();
        self.workspace.swapWorkspace(replacement);
        errdefer self.workspace.swapWorkspace(replacement);
        try self.loadConfiguration(.WORKSPACE);
        self.refreshWatches();
    }

    fn joinSourceOperations(self: *ConfigurationService) void {
        self.cancelReload();
        self.cancelUpdates();
        self.stopping_updates = false;
    }

    fn refreshWatches(self: *ConfigurationService) void {
        // Watching is optional, as on initial startup. Do not retain a
        // watcher for the previous sources if a replacement watch fails.
        if (self.settings_watcher) |watcher| watcher.setExtraPaths(&.{}) catch self.stopWatching();
    }

    /// Reload all scopes and report changed keys and language overrides.
    pub fn reload(self: *ConfigurationService) !void {
        try self.load();
    }

    /// Serializes the effective configuration scopes for the extension host's
    /// `$initializeConfiguration`/`$acceptConfigurationChanged` payload,
    /// mirroring `IConfigurationData` (`getConfigurationData` upstream).
    pub fn getConfigurationData(self: *ConfigurationService, arena: Allocator) !Value {
        var root: std.json.ObjectMap = .empty;
        try root.put(arena, "defaults", try modelJson(arena, &self.defaults));
        try root.put(arena, "policy", try emptyModelJson(arena));
        try root.put(arena, "application", try emptyModelJson(arena));
        try root.put(arena, "userLocal", try modelJson(arena, &self.user));
        try root.put(arena, "userRemote", try emptyModelJson(arena));
        try root.put(arena, "workspace", try modelJson(arena, &self.workspace_model));

        var folders = std.json.Array.init(arena);
        for (self.workspace.getWorkspace().folders.items) |folder| {
            const model = self.folder_consolidated.get(folder.resource) orelse continue;
            var pair = std.json.Array.init(arena);
            try pair.append(try fileUriJson(arena, folder.resource));
            try pair.append(try modelJson(arena, model));
            try folders.append(.{ .array = pair });
        }
        try root.put(arena, "folders", .{ .array = folders });
        try root.put(arena, "configurationScopes", .{ .array = std.json.Array.init(arena) });
        return .{ .object = root };
    }

    /// Updates workspace trust and reloads the effective configuration.
    pub fn updateWorkspaceTrust(self: *ConfigurationService, trusted: bool) !void {
        if (self.trusted == trusted) return;
        // Upstream reparses the cached workspace models and notifies the
        // restricted keys affected by the trust transition. This port keeps
        // the raw models and filters them when resolving values, so the
        // cached keys are sufficient; no disk reload is needed.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var changed_keys: std.StringArrayHashMapUnmanaged(void) = .empty;
        try self.collectTrustChangedKeys(arena.allocator(), &changed_keys, &self.user, false);
        try self.collectTrustChangedKeys(arena.allocator(), &changed_keys, &self.workspace_model, true);
        var folders = self.folders.valueIterator();
        while (folders.next()) |model| try self.collectTrustChangedKeys(arena.allocator(), &changed_keys, model.*, true);
        self.trusted = trusted;
        if (changed_keys.count() != 0) self.change_emitter.fire(.{ .source = .WORKSPACE, .keys = changed_keys.keys() }) catch {};
    }

    fn collectTrustChangedKeys(self: *ConfigurationService, allocator: Allocator, changed_keys: *std.StringArrayHashMapUnmanaged(void), model: *const ConfigurationModel, workspace_scope: bool) !void {
        for (model.getKeys()) |key| try self.collectTrustChangedKey(allocator, changed_keys, key, workspace_scope);
        for (model.overrides) |override| {
            for (override.keys) |key| try self.collectTrustChangedKey(allocator, changed_keys, key, workspace_scope);
        }
    }

    fn collectTrustChangedKey(self: *ConfigurationService, allocator: Allocator, changed_keys: *std.StringArrayHashMapUnmanaged(void), key: []const u8, workspace_scope: bool) !void {
        const property = self.registry.getConfigurationProperties().get(key);
        if (if (property) |registered| registered.restricted else workspace_scope)
            try changed_keys.put(allocator, try allocator.dupe(u8, key), {});
    }

    pub fn onDidChangeConfiguration(
        self: *ConfigurationService,
        ctx: anytype,
        callback: fn (change: configuration.Change, ctx: @TypeOf(ctx)) anyerror!void,
    ) !void {
        _ = try self.change_emitter.listen(ctx, callback);
    }

    /// ID-returning form of `onDidChangeConfiguration`, matching upstream's
    /// `IDisposable` subscription. Callers that outlive the listener use this
    /// so the subscription can be removed.
    pub fn listenConfigurationChange(
        self: *ConfigurationService,
        ctx: anytype,
        callback: fn (change: configuration.Change, ctx: @TypeOf(ctx)) anyerror!void,
    ) !usize {
        return self.change_emitter.listen(ctx, callback);
    }

    pub fn unlistenConfigurationChange(self: *ConfigurationService, id: usize) void {
        self.change_emitter.unlisten(id);
    }

    /// Reads all scopes into temporary models first, so a failed read leaves
    /// the previously loaded configuration intact.
    fn load(self: *ConfigurationService) !void {
        try self.loadConfiguration(.USER);
    }

    fn loadConfiguration(self: *ConfigurationService, target: configuration.ConfigurationTarget) !void {
        // An explicit reload supersedes an earlier all-scope read, including
        // a completed read still queued for delivery. Leave the debounce
        // timer armed for file events that have not started a read yet.
        if (self.settings_watcher) |watcher| watcher.cancelReload();
        var sources = try self.readSources(self.allocator, self.io);
        defer sources.deinit();
        try self.applySourcesForTarget(&sources, target);
    }

    /// Raw settings-file contents, read on the async Io by the watcher. The
    /// parsing/merge/commit stays on the TUI thread so `onDidChangeConfiguration`
    /// and the model swap happen on the event loop, matching upstream's
    /// `fileService.readFile` + configuration-cache flow.
    pub const FolderSettings = struct {
        text: ?[]u8,
    };

    pub const Sources = struct {
        allocator: Allocator,
        user: []?[]u8,
        workspace: ?[]u8,
        folders: []FolderSettings,

        pub fn deinit(self: *Sources) void {
            for (self.user) |maybe_text| {
                if (maybe_text) |text| self.allocator.free(text);
            }
            self.allocator.free(self.user);
            if (self.workspace) |text| self.allocator.free(text);
            for (self.folders) |folder| {
                if (folder.text) |text| self.allocator.free(text);
            }
            self.allocator.free(self.folders);
            self.* = undefined;
        }
    };

    /// Reads the user, workspace and folder settings files. Safe to run on a
    /// worker thread: it allocates with `allocator` and touches no model state.
    pub fn readSources(self: *const ConfigurationService, allocator: Allocator, io: Io) !Sources {
        const user = try allocator.alloc(?[]u8, self.user_settings_paths.len);
        @memset(user, null);
        errdefer {
            for (user) |maybe_text| if (maybe_text) |text| allocator.free(text);
            allocator.free(user);
        }
        for (self.user_settings_paths, 0..) |path, index| {
            user[index] = try readSettingsFileOpt(allocator, io, path);
        }

        const workspace_path = self.workspace.getWorkspace().configuration;
        const workspace_text: ?[]u8 = if (workspace_path) |path|
            try readSettingsFileOpt(allocator, io, path)
        else
            null;
        errdefer if (workspace_text) |text| allocator.free(text);

        const workspace_folders = self.workspace.getWorkspace().folders.items;
        const folders = try allocator.alloc(FolderSettings, workspace_folders.len);
        var initialized: usize = 0;
        errdefer {
            for (folders[0..initialized]) |folder| {
                if (folder.text) |text| allocator.free(text);
            }
            allocator.free(folders);
        }
        for (workspace_folders, 0..) |folder, index| {
            const path = try workspace_config.folderSettingsPath(allocator, folder.resource);
            defer allocator.free(path);
            folders[index] = .{
                .text = try readSettingsFileOpt(allocator, io, path),
            };
            initialized += 1;
        }

        return .{ .allocator = allocator, .user = user, .workspace = workspace_text, .folders = folders };
    }

    /// Parses the already-read sources and commits the new effective models on
    /// the TUI thread. The sources remain owned by the caller.
    pub fn applySources(self: *ConfigurationService, sources: *const Sources) !void {
        try self.applySourcesForTarget(sources, .USER);
    }

    fn applySourcesForTarget(self: *ConfigurationService, sources: *const Sources, target: configuration.ConfigurationTarget) !void {
        var new_defaults = try self.registry.buildDefaultModel(self.allocator);
        errdefer new_defaults.deinit();
        var new_user = try self.userModelFromSources(sources);
        errdefer new_user.deinit();

        var new_folders = std.StringHashMap(*ConfigurationModel).init(self.allocator);
        errdefer deinitFolderModels(self.allocator, &new_folders);
        const workspace_folders = self.workspace.getWorkspace().folders.items;
        for (workspace_folders, 0..) |folder, index| {
            if (index >= sources.folders.len) break;
            const model = try self.allocator.create(ConfigurationModel);
            errdefer self.allocator.destroy(model);
            model.* = if (sources.folders[index].text) |text|
                try ConfigurationModel.fromJson(self.allocator, text)
            else
                try ConfigurationModel.initEmpty(self.allocator);
            errdefer model.deinit();
            try new_folders.put(folder.resource, model);
        }

        // Upstream getWorkspaceConfigurationModel uses the folder model as the
        // workspace model when the window opens a single folder directly.
        const workspace_folder_model = if (self.workspace.getWorkspace().configuration == null and workspace_folders.len == 1)
            new_folders.get(workspace_folders[0].resource)
        else
            null;
        var new_workspace = if (workspace_folder_model) |model|
            try mergeModels(self.allocator, &.{model})
        else
            try self.workspaceModelFromText(sources.workspace);
        errdefer new_workspace.deinit();

        var new_user_consolidated = try mergeModels(self.allocator, &.{ &new_defaults, &new_user });
        errdefer new_user_consolidated.deinit();
        var new_workspace_consolidated = try mergeModels(
            self.allocator,
            &.{ &new_user_consolidated, &new_workspace },
        );
        errdefer new_workspace_consolidated.deinit();

        var new_folder_consolidated = std.StringHashMap(*ConfigurationModel).init(self.allocator);
        errdefer deinitFolderModels(self.allocator, &new_folder_consolidated);
        var folder_iterator = new_folders.iterator();
        while (folder_iterator.next()) |entry| {
            const consolidated = try self.allocator.create(ConfigurationModel);
            errdefer self.allocator.destroy(consolidated);
            consolidated.* = try mergeModels(
                self.allocator,
                &.{ &new_workspace_consolidated, entry.value_ptr.* },
            );
            errdefer consolidated.deinit();
            try new_folder_consolidated.put(entry.key_ptr.*, consolidated);
        }

        // Compare the old and new scopes before releasing their arenas. Like
        // upstream's compareAndUpdate*Configuration, removed settings and
        // override changes count, but unchanged settings do not.
        var change_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer change_arena.deinit();
        var change = configurationModels.ConfigurationChange.init(change_arena.allocator());
        try change.compare(&self.defaults, &new_defaults);
        try change.compare(&self.user, &new_user);
        try change.compare(&self.workspace_model, &new_workspace);
        var previous_folders = self.folders.iterator();
        while (previous_folders.next()) |entry| {
            try change.compare(entry.value_ptr.*, new_folders.get(entry.key_ptr.*));
        }
        var current_folders = new_folders.iterator();
        while (current_folders.next()) |entry| {
            if (!self.folders.contains(entry.key_ptr.*)) try change.compare(null, entry.value_ptr.*);
        }

        // Commit. No fallible operations follow, so the errdefers above do not
        // run after the old models are released.
        self.defaults.deinit();
        self.defaults = new_defaults;
        self.user.deinit();
        self.user = new_user;
        self.workspace_model.deinit();
        self.workspace_model = new_workspace;
        self.user_consolidated.deinit();
        self.user_consolidated = new_user_consolidated;

        deinitFolderModels(self.allocator, &self.folders);
        self.folders = new_folders;
        deinitFolderModels(self.allocator, &self.folder_consolidated);
        self.folder_consolidated = new_folder_consolidated;
        self.workspace_consolidated.deinit();
        self.workspace_consolidated = new_workspace_consolidated;

        // A native file-watcher reload reads all scopes in a single batch.
        // Preserve its single notification, with the merged affected keys.
        if (change.keys.items.len != 0 or change.overrides.items.len != 0)
            self.change_emitter.fire(change.event(target)) catch {};
    }

    fn userModelFromSources(self: *ConfigurationService, sources: *const Sources) !ConfigurationModel {
        if (sources.user.len == 0) return ConfigurationModel.initEmpty(self.allocator);
        if (sources.user.len == 1) {
            return if (sources.user[0]) |text|
                ConfigurationModel.fromJson(self.allocator, text)
            else
                ConfigurationModel.initEmpty(self.allocator);
        }

        var models = std.array_list.Managed(*ConfigurationModel).init(self.allocator);
        defer models.deinit();
        defer {
            for (models.items) |model| {
                model.deinit();
                self.allocator.destroy(model);
            }
        }
        for (sources.user) |maybe_text| {
            const text = maybe_text orelse continue;
            const model = try self.allocator.create(ConfigurationModel);
            errdefer self.allocator.destroy(model);
            model.* = try ConfigurationModel.fromJson(self.allocator, text);
            try models.append(model);
        }
        if (models.items.len == 0) return ConfigurationModel.initEmpty(self.allocator);
        const pointers = try self.allocator.alloc(*const ConfigurationModel, models.items.len);
        defer self.allocator.free(pointers);
        for (models.items, 0..) |model, index| pointers[index] = model;
        return ConfigurationModel.merge(self.allocator, pointers);
    }

    fn workspaceModelFromText(self: *ConfigurationService, text: ?[]const u8) !ConfigurationModel {
        const content = text orelse return ConfigurationModel.initEmpty(self.allocator);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const sanitized = try configurationModels.stripJsonc(arena.allocator(), content);
        const raw = std.json.parseFromSliceLeaky(Value, arena.allocator(), sanitized, .{
            .duplicate_field_behavior = .use_last,
        }) catch return ConfigurationModel.initEmpty(self.allocator);
        if (raw != .object) return ConfigurationModel.initEmpty(self.allocator);
        const settings = raw.object.get("settings") orelse
            return ConfigurationModel.initEmpty(self.allocator);
        return ConfigurationModel.fromValue(self.allocator, settings);
    }

    fn serializeForInterface(context: *anyopaque, arena: Allocator) !Value {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        return self.getConfigurationData(arena);
    }

    fn reloadForInterface(context: *anyopaque) !void {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        try self.reload();
    }

    pub fn interface(self: *ConfigurationService) configuration.IConfigurationService {
        return .{ .context = self, .configuration_data = serializeForInterface, .reload_all = reloadForInterface, .get_value = getValueForInterface, .get_value_with_overrides = getValueWithOverridesForInterface, .get_scope = getScopeForInterface, .inspect_fn = inspectForInterface, .keys_fn = keysForInterface, .update_value = updateValueForInterface, .update_resource_value = updateResourceValueForInterface, .request_update = requestUpdate, .on_did_change_configuration = &self.change_emitter };
    }

    fn inspectForInterface(context: *anyopaque, key: []const u8, overrides: configuration.Overrides) configuration.ConfigurationValue {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        return self.inspect(key, overrides);
    }

    fn keysForInterface(context: *anyopaque) configuration.Keys {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        return self.keys();
    }

    fn getScopeForInterface(context: *anyopaque, key: []const u8) ?configuration.ConfigurationScope {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        const property = self.registry.getConfigurationProperties().get(key) orelse return null;
        return property.scope;
    }

    fn updateValueForInterface(context: *anyopaque, key: []const u8, value: ?Value, target: configuration.ConfigurationTarget) !void {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        try self.updateValue(key, value, target);
    }

    fn updateResourceValueForInterface(context: *anyopaque, key: []const u8, value: ?Value, overrides: configuration.Overrides, target: ?configuration.ConfigurationTarget) !void {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        try self.updateResourceValue(key, value, overrides, target);
    }

    fn getValueForInterface(context: *anyopaque, key: []const u8) ?*const Value {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        return self.getValue(key, .{});
    }

    fn getValueWithOverridesForInterface(context: *anyopaque, key: []const u8, overrides: configuration.Overrides) ?*const Value {
        const self: *ConfigurationService = @ptrCast(@alignCast(context));
        return self.getValue(key, overrides);
    }

    /// Returns the effective value for `section`, or a folder-specific value
    /// when `overrides.resource` names a workspace folder. The pointer is owned
    /// by the service and stays valid until the next reload.
    pub fn getValue(
        self: *ConfigurationService,
        section: []const u8,
        overrides: configuration.Overrides,
    ) ?*const Value {
        const property = self.registry.getConfigurationProperties().get(section);
        const ignore_workspace = if (property) |registered| !self.allowsWorkspaceValue(registered) else !self.trusted;
        if (ignore_workspace) {
            const model: *const ConfigurationModel = if (overrides.override_identifier) |identifier|
                self.user_consolidated.resolveOverride(identifier) catch return null
            else
                &self.user_consolidated;
            if (model.getValue(section)) |value| return value;
            return if (property) |registered| &registered.default else null;
        }
        const model = self.effectiveModel(overrides) orelse return null;
        if (overrides.override_identifier) |identifier| {
            const overridden = model.resolveOverride(identifier) catch return null;
            return overridden.getValue(section);
        }
        return model.getValue(section);
    }

    /// Convenience for boolean settings such as `explorer.excludeGitIgnore`.
    pub fn getBool(self: *ConfigurationService, section: []const u8, default: bool) bool {
        const value = self.getValue(section, .{}) orelse return default;
        return switch (value.*) {
            .bool => |inner| inner,
            else => default,
        };
    }

    pub fn inspect(
        self: *ConfigurationService,
        section: []const u8,
        overrides: configuration.Overrides,
    ) configuration.ConfigurationValue {
        _ = self.scratch.reset(.retain_capacity);
        const scratch = self.scratch.allocator();
        const folder_model = self.folderModel(overrides.resource);
        const effective = self.effectiveModel(overrides) orelse &self.workspace_consolidated;
        var value = effective.getValue(section);
        var override_identifiers: []const []const u8 = &.{};
        var allow_workspace = true;
        if (self.registry.getConfigurationProperties().get(section)) |property| {
            allow_workspace = self.allowsWorkspaceValue(property);
        } else if (!self.trusted) {
            allow_workspace = false;
        }
        if (!allow_workspace) {
            const model: *const ConfigurationModel = if (overrides.override_identifier) |identifier|
                self.user_consolidated.resolveOverride(identifier) catch &self.user_consolidated
            else
                &self.user_consolidated;
            value = model.getValue(section);
        } else if (overrides.override_identifier) |identifier| {
            const overridden = effective.resolveOverride(identifier) catch null;
            if (overridden) |model| value = model.getValue(section);
        }
        if (overrides.override_identifier) |identifier| {
            const ids = scratch.alloc([]const u8, 1) catch null;
            if (ids) |slice| {
                slice[0] = identifier;
                override_identifiers = slice;
            }
        }
        const identifier = overrides.override_identifier;
        return .{
            .default = self.defaults.getValue(section),
            .user = self.user.getValue(section),
            .workspace = if (allow_workspace) self.workspace_model.getValue(section) else null,
            .workspace_folder = if (allow_workspace) (if (folder_model) |model| model.getValue(section) else null) else null,
            .value = value,
            .override_identifiers = override_identifiers,
            .default_inspect = inspectScope(&self.defaults, section, identifier, scratch),
            .application_inspect = .{},
            .user_inspect = inspectScope(&self.user, section, identifier, scratch),
            .user_local_inspect = inspectScope(&self.user, section, identifier, scratch),
            .user_remote_inspect = .{},
            .workspace_inspect = if (allow_workspace) inspectScope(&self.workspace_model, section, identifier, scratch) else .{},
            .workspace_folder_inspect = if (allow_workspace) (if (folder_model) |model| inspectScope(@constCast(model), section, identifier, scratch) else .{}) else .{},
            .memory_inspect = .{},
            .policy = null,
        };
    }

    fn inspectScope(
        model: *ConfigurationModel,
        section: []const u8,
        identifier: ?[]const u8,
        scratch: Allocator,
    ) configuration.InspectValue {
        const override_value = if (identifier) |id| model.getOverrideValue(section, id) catch null else null;
        var overrides = std.array_list.Managed(configuration.OverrideValue).init(scratch);
        for (model.overrides) |entry| {
            const entry_value = configuration.getConfigurationValue(&entry.contents, section) orelse continue;
            overrides.append(.{ .identifiers = entry.identifiers, .value = entry_value }) catch break;
        }
        return .{
            .value = model.getValue(section),
            .override_value = override_value,
            .overrides = overrides.toOwnedSlice() catch &.{},
        };
    }

    fn allowsWorkspaceValue(self: *ConfigurationService, property: registry_mod.Property) bool {
        if (property.restricted and !self.trusted) return false;
        return switch (property.scope) {
            .APPLICATION, .MACHINE, .APPLICATION_MACHINE, .MACHINE_OVERRIDABLE => false,
            else => true,
        };
    }

    /// Returns the settings files this service reads. The watcher uses the
    /// same list so both always agree on the watched scopes. The caller owns
    /// the paths and the outer slice.
    /// Writes a user setting to the highest-precedence user settings file and
    /// reloads the effective model. JSONC comments are not preserved when the
    /// file has to be rewritten; the terminal keeps the parsed value tree.
    pub fn updateValue(self: *ConfigurationService, key: []const u8, value: ?Value, target: configuration.ConfigurationTarget) !void {
        if (target != .USER and target != .USER_LOCAL) return error.UnsupportedConfigurationTarget;
        if (self.user_settings_paths.len == 0) return error.NoWritableUserSettings;
        try self.writeSettings(self.user_settings_paths[self.user_settings_paths.len - 1], false, key, value, null);
    }

    /// Writes a setting while preserving an explicit JSON `null`.
    ///
    /// Upstream `IConfigurationService.updateValue(key, null)` writes JSON
    /// `null` for nullable schemas (for example `workbench.iconTheme: null`
    /// meaning "no file icons"), while an absent/`undefined` value removes the
    /// key. This port's optional value conflates the two and the regular write
    /// path treats `null` as removal, which is what the settings editor's reset
    /// path expects. Theme selection uses this entry point so a chosen `null`
    /// survives the settings reload.
    pub fn updateValuePreservingNull(self: *ConfigurationService, key: []const u8, value: ?Value, target: configuration.ConfigurationTarget) !void {
        switch (target) {
            .USER, .USER_LOCAL => {
                if (self.user_settings_paths.len == 0) return error.NoWritableUserSettings;
                try self.writeSettingsPreservingNull(self.user_settings_paths[self.user_settings_paths.len - 1], false, key, value, null);
            },
            .WORKSPACE => {
                if (self.workspace.getWorkspace().configuration) |path| {
                    try self.writeSettingsPreservingNull(path, true, key, value, null);
                } else {
                    const folders = self.workspace.getWorkspace().folders.items;
                    if (folders.len != 1) return error.NoWorkspaceFolder;
                    const path = try workspace_config.folderSettingsPath(self.allocator, folders[0].resource);
                    defer self.allocator.free(path);
                    try self.writeSettingsPreservingNull(path, false, key, value, null);
                }
            },
            else => return error.UnsupportedConfigurationTarget,
        }
    }

    fn hasLanguageValue(model: *const ConfigurationModel, key: []const u8, language: ?[]const u8) bool {
        const identifier = language orelse return false;
        for (model.overrides) |entry| {
            for (entry.identifiers) |candidate| {
                if (std.mem.eql(u8, candidate, identifier) and configuration.getConfigurationValue(&entry.contents, key) != null) return true;
            }
        }
        return false;
    }

    /// TextResourceConfigurationService's effective-target rule, projected
    /// onto the local user/workspace/folder stores. Application/remote/memory
    /// stores are not available in the terminal configuration service.
    pub fn updateResourceValue(self: *ConfigurationService, key: []const u8, value: ?Value, overrides: configuration.Overrides, explicit_target: ?configuration.ConfigurationTarget) !void {
        const allow_workspace = if (self.registry.getConfigurationProperties().get(key)) |property| self.allowsWorkspaceValue(property) else self.trusted;
        const folder = if (allow_workspace) self.folderModel(overrides.resource) else null;
        const language = overrides.override_identifier;
        const folder_language = if (folder) |model| hasLanguageValue(model, key, language) else false;
        const workspace_language = allow_workspace and hasLanguageValue(&self.workspace_model, key, language);
        const user_language = hasLanguageValue(&self.user, key, language);
        const target: configuration.ConfigurationTarget = explicit_target orelse if (folder_language) .WORKSPACE_FOLDER else if (workspace_language) .WORKSPACE else if (user_language) .USER_LOCAL else if (folder != null and folder.?.getValue(key) != null) .WORKSPACE_FOLDER else if (allow_workspace and self.workspace_model.getValue(key) != null) .WORKSPACE else .USER_LOCAL;
        const use_language = folder_language or workspace_language or user_language or hasLanguageValue(&self.defaults, key, language);
        const identifier = if (overrides.scope_to_language) |enabled| (if (enabled) language else null) else if (use_language) language else null;
        switch (target) {
            .USER, .USER_LOCAL => {
                if (self.user_settings_paths.len == 0) return error.NoWritableUserSettings;
                try self.writeSettings(self.user_settings_paths[self.user_settings_paths.len - 1], false, key, value, identifier);
            },
            .WORKSPACE_FOLDER => {
                if (!allow_workspace) return error.UnsupportedConfigurationTarget;
                const resource = overrides.resource orelse return error.NoWorkspaceFolder;
                const selected = self.workspace.getWorkspaceFolder(resource) orelse return error.NoWorkspaceFolder;
                const path = try workspace_config.folderSettingsPath(self.allocator, selected.resource);
                defer self.allocator.free(path);
                try self.writeSettings(path, false, key, value, identifier);
            },
            .WORKSPACE => {
                if (!allow_workspace) return error.UnsupportedConfigurationTarget;
                if (self.workspace.getWorkspace().configuration) |path| {
                    try self.writeSettings(path, true, key, value, identifier);
                } else {
                    const folders = self.workspace.getWorkspace().folders.items;
                    if (folders.len != 1) return error.NoWorkspaceFolder;
                    const path = try workspace_config.folderSettingsPath(self.allocator, folders[0].resource);
                    defer self.allocator.free(path);
                    try self.writeSettings(path, false, key, value, identifier);
                }
            },
            else => return error.UnsupportedConfigurationTarget,
        }
    }

    fn writeSettings(self: *ConfigurationService, path: []const u8, is_workspace_file: bool, key: []const u8, value: ?Value, language: ?[]const u8) !void {
        return self.writeSettingsInternal(path, is_workspace_file, key, value, language, false);
    }

    fn writeSettingsPreservingNull(self: *ConfigurationService, path: []const u8, is_workspace_file: bool, key: []const u8, value: ?Value, language: ?[]const u8) !void {
        return self.writeSettingsInternal(path, is_workspace_file, key, value, language, true);
    }

    fn writeSettingsInternal(self: *ConfigurationService, path: []const u8, is_workspace_file: bool, key: []const u8, value: ?Value, language: ?[]const u8, null_is_value: bool) !void {
        if (self.window) |window| if (@import("ui").WorkerIo.inFiber(window.io)) {
            try dispatch.workerCall(window.io, writeSettingsFileInternal, .{ self.allocator, self.io, path, is_workspace_file, key, value, language, null_is_value });
            // Match loadConfiguration before yielding to the worker read.
            if (self.settings_watcher) |watcher| watcher.cancelReload();
            var sources = try dispatch.workerCall(window.io, readSources, .{ self, self.allocator, self.io });
            defer sources.deinit();
            try self.applySources(&sources);
            return;
        };
        try writeSettingsFileInternal(self.allocator, self.io, path, is_workspace_file, key, value, language, null_is_value);
        try self.reload();
    }

    fn writeSettingsFileInternal(allocator: Allocator, io: Io, path: []const u8, is_workspace_file: bool, key: []const u8, value: ?Value, language: ?[]const u8, null_is_value: bool) !void {
        const current = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_settings_file_size)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (current) |bytes| allocator.free(bytes);
        const text = current orelse "{\n}\n";

        var segments: [3][]const u8 = undefined;
        var count: usize = 0;
        if (is_workspace_file) {
            segments[count] = "settings";
            count += 1;
        }
        var language_key: ?[]u8 = null;
        defer if (language_key) |owned| allocator.free(owned);
        if (language) |identifier| {
            language_key = try std.fmt.allocPrint(allocator, "[{s}]", .{identifier});
            segments[count] = language_key.?;
            count += 1;
        }
        segments[count] = key;
        count += 1;

        const updated = try jsonEditing.writeTextWithOptions(allocator, text, segments[0..count], value, .{ .null_is_value = null_is_value });
        defer allocator.free(updated);
        if (std.fs.path.dirname(path)) |dir| try Io.Dir.cwd().createDirPath(io, dir);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = updated });
    }

    /// The configuration editing boundary for workbench migrations. Each
    /// source is edited independently, preserving its own language overrides
    /// and avoiding merged-value writes into the wrong target.
    pub const SourceEditor = struct {
        context: *const anyopaque,
        edit: *const fn (*const anyopaque, Allocator, []const u8, bool) anyerror!?[]u8,
    };

    pub fn editConfigurationSources(self: *ConfigurationService, added_folder: ?[]const u8, editor: SourceEditor) !void {
        var changed = false;
        if (added_folder == null) {
            for (self.user_settings_paths) |path| changed = self.editConfigurationSource(path, false, editor) or changed;
            if (self.workspace.getWorkspace().configuration) |path| changed = self.editConfigurationSource(path, true, editor) or changed;
        }
        for (self.workspace.getWorkspace().folders.items) |folder| {
            if (added_folder) |resource| if (!std.mem.eql(u8, folder.resource, resource)) continue;
            const path = try workspace_config.folderSettingsPath(self.allocator, folder.resource);
            defer self.allocator.free(path);
            changed = self.editConfigurationSource(path, false, editor) or changed;
        }
        if (changed) try self.reload();
    }

    fn editConfigurationSource(self: *ConfigurationService, path: []const u8, workspace_file: bool, editor: SourceEditor) bool {
        return self.editConfigurationSourceImpl(path, workspace_file, editor) catch |err| {
            // Like the upstream migration Promise.allSettled, an invalid or
            // inaccessible settings target does not block another target.
            std.log.scoped(.configuration).warn("cannot edit settings {s}: {s}", .{ path, @errorName(err) });
            return false;
        };
    }

    fn editConfigurationSourceImpl(self: *ConfigurationService, path: []const u8, workspace_file: bool, editor: SourceEditor) !bool {
        const cwd = Io.Dir.cwd();
        const text = cwd.readFileAlloc(self.io, path, self.allocator, .limited(max_settings_file_size)) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer self.allocator.free(text);
        const replacement = (try editor.edit(editor.context, self.allocator, text, workspace_file)) orelse return false;
        defer self.allocator.free(replacement);
        const current = try cwd.readFileAlloc(self.io, path, self.allocator, .limited(max_settings_file_size));
        defer self.allocator.free(current);
        if (!std.mem.eql(u8, text, current)) return false;
        var atomic = try cwd.createFileAtomic(self.io, path, .{ .replace = true });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, replacement);
        try atomic.replace(self.io);
        return true;
    }

    pub fn settingsFilePaths(self: *const ConfigurationService, allocator: Allocator) ![]const []u8 {
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| allocator.free(path);
            paths.deinit(allocator);
        }

        for (self.user_settings_paths) |path| {
            try paths.append(allocator, try allocator.dupe(u8, path));
        }
        if (self.workspace.getWorkspace().configuration) |path| {
            try paths.append(allocator, try allocator.dupe(u8, path));
        }
        for (self.workspace.getWorkspace().folders.items) |folder| {
            const path = try workspace_config.folderSettingsPath(allocator, folder.resource);
            try paths.append(allocator, path);
        }
        return try paths.toOwnedSlice(allocator);
    }

    pub fn freeSettingsFilePaths(self: *const ConfigurationService, allocator: Allocator, paths: []const []u8) void {
        _ = self;
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }

    fn dupePaths(allocator: Allocator, paths: []const []const u8) ![]const []u8 {
        const copies = try allocator.alloc([]u8, paths.len);
        errdefer allocator.free(copies);
        var initialized: usize = 0;
        errdefer {
            for (copies[0..initialized]) |path| allocator.free(path);
        }
        for (paths, 0..) |path, index| {
            copies[index] = try allocator.dupe(u8, path);
            initialized += 1;
        }
        return copies;
    }

    fn freePaths(allocator: Allocator, paths: []const []u8) void {
        for (paths) |path| allocator.free(path);
        if (paths.len > 0) allocator.free(paths);
    }

    pub fn keys(self: *const ConfigurationService) configuration.Keys {
        return .{
            .default = self.defaults.getKeys(),
            .user = self.user.getKeys(),
            .workspace = self.workspace_model.getKeys(),
            .workspace_folder = &.{},
        };
    }

    fn effectiveModel(self: *ConfigurationService, overrides: configuration.Overrides) ?*ConfigurationModel {
        if (self.folderConsolidated(overrides.resource)) |model| return model;
        return &self.workspace_consolidated;
    }

    fn folderModel(self: *const ConfigurationService, resource: ?[]const u8) ?*const ConfigurationModel {
        const path = resource orelse return null;
        const folder = self.workspace.getWorkspaceFolder(path) orelse return null;
        return self.folders.get(folder.resource);
    }

    fn folderConsolidated(self: *const ConfigurationService, resource: ?[]const u8) ?*ConfigurationModel {
        const path = resource orelse return null;
        const folder = self.workspace.getWorkspaceFolder(path) orelse return null;
        return self.folder_consolidated.get(folder.resource);
    }

    /// Merges every user layer in precedence order (later files win). A
    /// missing or unparsable file behaves like an empty layer, exactly like a
    /// single user settings file did before the VS Code profile was added.
    fn readUserModel(self: *ConfigurationService) !ConfigurationModel {
        if (self.user_settings_paths.len == 0) {
            return ConfigurationModel.initEmpty(self.allocator);
        }
        if (self.user_settings_paths.len == 1) {
            return self.readModel(self.user_settings_paths[0]);
        }

        var models = std.array_list.Managed(*ConfigurationModel).init(self.allocator);
        defer models.deinit();
        defer {
            for (models.items) |model| {
                model.deinit();
                self.allocator.destroy(model);
            }
        }
        for (self.user_settings_paths) |path| {
            const model = try self.allocator.create(ConfigurationModel);
            errdefer self.allocator.destroy(model);
            model.* = try self.readModel(path);
            try models.append(model);
        }

        const pointers = try self.allocator.alloc(*const ConfigurationModel, models.items.len);
        defer self.allocator.free(pointers);
        for (models.items, 0..) |model, index| pointers[index] = model;
        return ConfigurationModel.merge(self.allocator, pointers);
    }

    fn readModel(self: *ConfigurationService, path: ?[]const u8) !ConfigurationModel {
        const value = path orelse return ConfigurationModel.initEmpty(self.allocator);
        const text = (try self.readSettingsFile(value)) orelse return ConfigurationModel.initEmpty(self.allocator);
        defer self.allocator.free(text);
        return ConfigurationModel.fromJson(self.allocator, text);
    }

    fn readWorkspaceModel(self: *ConfigurationService) !ConfigurationModel {
        const path = self.workspace.getWorkspace().configuration orelse
            return ConfigurationModel.initEmpty(self.allocator);
        const text = (try self.readSettingsFile(path)) orelse
            return ConfigurationModel.initEmpty(self.allocator);
        defer self.allocator.free(text);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const sanitized = try configurationModels.stripJsonc(arena.allocator(), text);
        const raw = std.json.parseFromSliceLeaky(Value, arena.allocator(), sanitized, .{
            .duplicate_field_behavior = .use_last,
        }) catch return ConfigurationModel.initEmpty(self.allocator);
        if (raw != .object) return ConfigurationModel.initEmpty(self.allocator);
        const settings = raw.object.get("settings") orelse
            return ConfigurationModel.initEmpty(self.allocator);
        return ConfigurationModel.fromValue(self.allocator, settings);
    }

    fn readFolderModel(self: *ConfigurationService, folder: []const u8) !ConfigurationModel {
        const path = try workspace_config.folderSettingsPath(self.allocator, folder);
        defer self.allocator.free(path);
        const text = (try self.readSettingsFile(path)) orelse
            return ConfigurationModel.initEmpty(self.allocator);
        defer self.allocator.free(text);
        return ConfigurationModel.fromJson(self.allocator, text);
    }

    fn readSettingsFile(self: *ConfigurationService, path: []const u8) !?[]u8 {
        return readSettingsFileOpt(self.allocator, self.io, path);
    }
};

/// Services can subscribe before the initial settings model is loaded.
/// Profile and workspace changes subsequently use the same live service.
pub const ConfigurationServiceBinding = struct {
    service: ?*ConfigurationService = null,
    listener: ?event.SignalSubscription = null,
    on_did_change_configuration: Emitter(configuration.Change),

    pub fn init(allocator: Allocator) ConfigurationServiceBinding {
        return .{ .on_did_change_configuration = .init(allocator) };
    }

    pub fn deinit(self: *ConfigurationServiceBinding) void {
        if (self.listener) |listener| listener.dispose();
        self.on_did_change_configuration.deinit();
    }

    pub fn bind(self: *ConfigurationServiceBinding, service: ?*ConfigurationService) !void {
        if (self.service == service) return;
        const owner = service orelse self.service orelse return;
        // Observables may have read their fallback before the first model
        // was ready. Supply actual affected keys, including removed values
        // on detach, so key-filtered listeners update on the first bind.
        var arena = std.heap.ArenaAllocator.init(owner.allocator);
        defer arena.deinit();
        var change = configurationModels.ConfigurationChange.init(arena.allocator());
        try change.compare(if (self.service) |old| &old.workspace_consolidated else null, if (service) |current| &current.workspace_consolidated else null);
        const next = if (service) |current| try current.change_emitter.listenDisposable(self, forwardChange) else null;
        if (self.listener) |listener| listener.dispose();
        self.listener = next;
        self.service = service;
        self.on_did_change_configuration.fire(change.event(.DEFAULT)) catch {};
    }

    fn serializeForInterface(context: *anyopaque, arena: Allocator) !Value {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return .null;
        return service.getConfigurationData(arena);
    }

    fn reloadForInterface(context: *anyopaque) !void {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return error.ConfigurationUnavailable;
        try service.reload();
    }

    pub fn interface(self: *ConfigurationServiceBinding) configuration.IConfigurationService {
        return .{ .context = self, .configuration_data = serializeForInterface, .reload_all = reloadForInterface, .get_value = getValue, .get_value_with_overrides = getValueWithOverrides, .get_scope = getScope, .inspect_fn = inspect, .keys_fn = keys, .update_value = updateValue, .update_resource_value = updateResourceValue, .request_update = requestUpdate, .on_did_change_configuration = &self.on_did_change_configuration };
    }

    fn getValue(context: *anyopaque, key: []const u8) ?*const Value {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return null;
        return service.getValue(key, .{});
    }

    fn keys(context: *anyopaque) configuration.Keys {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        return if (self.service) |service| service.keys() else .{};
    }

    fn getScope(context: *anyopaque, key: []const u8) ?configuration.ConfigurationScope {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return null;
        return service.interface().getScope(key);
    }

    fn inspect(context: *anyopaque, key: []const u8, overrides: configuration.Overrides) configuration.ConfigurationValue {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return .{};
        return service.inspect(key, overrides);
    }

    fn getValueWithOverrides(context: *anyopaque, key: []const u8, overrides: configuration.Overrides) ?*const Value {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return null;
        return service.getValue(key, overrides);
    }

    fn updateValue(context: *anyopaque, key: []const u8, value: ?Value, target: configuration.ConfigurationTarget) !void {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return error.ConfigurationUnavailable;
        try service.updateValue(key, value, target);
    }

    fn updateResourceValue(context: *anyopaque, key: []const u8, value: ?Value, overrides: configuration.Overrides, target: ?configuration.ConfigurationTarget) !void {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return error.ConfigurationUnavailable;
        try service.updateResourceValue(key, value, overrides, target);
    }

    fn requestUpdate(context: *anyopaque, key: []const u8, value: ?Value, overrides: configuration.Overrides, target: ?configuration.ConfigurationTarget, listener: ?configuration.UpdateListener) !?@import("../../../../base/common/lifecycle.zig").IDisposable {
        const self: *ConfigurationServiceBinding = @ptrCast(@alignCast(context));
        const service = self.service orelse return error.ConfigurationUnavailable;
        return service.interface().requestUpdateResourceValue(key, value, overrides, target, listener);
    }

    fn forwardChange(change: configuration.Change, self: *ConfigurationServiceBinding) !void {
        try self.on_did_change_configuration.fire(change);
    }
};

fn emptyModelJson(arena: Allocator) !Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "contents", .{ .object = .empty });
    try object.put(arena, "keys", .{ .array = std.json.Array.init(arena) });
    try object.put(arena, "overrides", .{ .array = std.json.Array.init(arena) });
    return .{ .object = object };
}

fn modelJson(arena: Allocator, model: *const ConfigurationModel) !Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "contents", try configuration.cloneValue(arena, model.contents));

    var keys = std.json.Array.init(arena);
    for (model.getKeys()) |key| try keys.append(.{ .string = try arena.dupe(u8, key) });
    try object.put(arena, "keys", .{ .array = keys });

    var overrides = std.json.Array.init(arena);
    for (model.overrides) |override| {
        var entry: std.json.ObjectMap = .empty;
        var identifiers = std.json.Array.init(arena);
        for (override.identifiers) |identifier| try identifiers.append(.{ .string = try arena.dupe(u8, identifier) });
        try entry.put(arena, "identifiers", .{ .array = identifiers });
        var override_keys = std.json.Array.init(arena);
        for (override.keys) |key| try override_keys.append(.{ .string = try arena.dupe(u8, key) });
        try entry.put(arena, "keys", .{ .array = override_keys });
        try entry.put(arena, "contents", try configuration.cloneValue(arena, override.contents));
        try overrides.append(.{ .object = entry });
    }
    try object.put(arena, "overrides", .{ .array = overrides });
    return .{ .object = object };
}

fn fileUriJson(arena: Allocator, path: []const u8) !Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "$mid", .{ .integer = 1 });
    try object.put(arena, "scheme", .{ .string = "file" });
    try object.put(arena, "authority", .{ .string = "" });
    try object.put(arena, "path", .{ .string = try arena.dupe(u8, path) });
    try object.put(arena, "query", .{ .string = "" });
    try object.put(arena, "fragment", .{ .string = "" });
    return .{ .object = object };
}

fn mergeModels(
    allocator: Allocator,
    models: []const *const ConfigurationModel,
) !ConfigurationModel {
    return ConfigurationModel.merge(allocator, models);
}

fn deinitFolderModels(
    allocator: Allocator,
    map: *std.StringHashMap(*ConfigurationModel),
) void {
    var iterator = map.valueIterator();
    while (iterator.next()) |model| {
        model.*.deinit();
        allocator.destroy(model.*);
    }
    map.deinit();
}

// ---------------------------------------------------------------------------
// Settings-file watcher
//
// Terminal host for the watcher wiring that upstream keeps in the browser
// `ConfigurationService` (a file-service change event triggers
// `reloadConfiguration`). Subscribe to changes from the shared file service,
// debounce changes affecting configured resources, and apply completed reads on the window.
// ---------------------------------------------------------------------------

const files = @import("../../../../platform/files/common/files.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");

pub const ReloadCallback = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque) void,
};

/// Reads one settings file. Missing/unreadable files are treated as absent;
/// only allocation failures escape, matching the synchronous readers above.
fn readSettingsFileOpt(allocator: Allocator, io: Io, path: []const u8) !?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_settings_file_size)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

const AsyncReloadResult = union(enum) {
    sources: ConfigurationService.Sources,
    err: anyerror,
};

const AsyncReloadJob = struct {
    watcher: *SettingsWatcher,
    completion: dispatch.Task,
    future: Io.Future(AsyncReloadResult),

    io: Io,

    fn deinit(self: *AsyncReloadJob, allocator: Allocator) void {
        allocator.destroy(self);
    }
};

fn runAsyncReload(job: *AsyncReloadJob) AsyncReloadResult {
    defer job.completion.post();
    const service = job.watcher.configuration_service;
    return .{ .sources = dispatch.workerCall(job.io, ConfigurationService.readSources, .{ service, job.watcher.allocator, dispatch.backingIo(job.io) }) catch |err| return .{ .err = err } };
}

pub const SettingsWatcher = struct {
    allocator: Allocator,
    io: Io,
    configuration_service: *ConfigurationService,
    service: files.IFileService,
    subscriptions: std.ArrayList(files.FileWatch) = .empty,
    change_listener: usize,
    reload_timer: dispatch.Task,
    on_reload: ?ReloadCallback = null,
    reload_count: usize = 0,
    last_reload_failed: bool = false,
    /// When set, settings files are read on this Io and the models are applied
    /// on the window thread when the read completes. Null keeps the synchronous test/startup
    /// path.
    async_io: ?Io = null,
    reload_job: ?*AsyncReloadJob = null,
    reload_pending: bool = false,

    pub fn init(
        allocator: Allocator,
        io: Io,
        configuration_service: *ConfigurationService,
        service: files.IFileService,
        window: *dispatch.Queue,
    ) !*SettingsWatcher {
        const self = try allocator.create(SettingsWatcher);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .configuration_service = configuration_service,
            .service = service,
            .change_listener = try service.on_did_files_change.listen(self, onFileChanges),
            .reload_timer = .{ .queue = window, .context = self, .run = reload },
        };
        errdefer service.on_did_files_change.unlisten(self.change_listener);
        try self.setExtraPaths(&.{});
        return self;
    }

    pub fn deinit(self: *SettingsWatcher) void {
        self.service.on_did_files_change.unlisten(self.change_listener);
        self.reload_timer.schedule(null);
        self.cancelReload();
        self.disposeSubscriptions(&self.subscriptions);
        self.allocator.destroy(self);
    }

    fn disposeSubscriptions(self: *SettingsWatcher, subscriptions: *std.ArrayList(files.FileWatch)) void {
        for (subscriptions.items) |handle| handle.dispose();
        subscriptions.deinit(self.allocator);
    }

    pub fn setExtraPaths(self: *SettingsWatcher, paths: []const []const u8) !void {
        const settings = try self.configuration_service.settingsFilePaths(self.allocator);
        defer self.configuration_service.freeSettingsFilePaths(self.allocator, settings);
        var next: std.ArrayList(files.FileWatch) = .empty;
        errdefer self.disposeSubscriptions(&next);
        try next.ensureTotalCapacity(self.allocator, settings.len + paths.len);
        for (settings) |path| next.appendAssumeCapacity(try self.service.watch(.{ .scheme = "file", .path = .{ .raw = path } }, .{ .recursive = false }));
        for (paths) |path| next.appendAssumeCapacity(try self.service.watch(.{ .scheme = "file", .path = .{ .raw = path } }, .{ .recursive = false }));
        self.disposeSubscriptions(&self.subscriptions);
        self.subscriptions = next;
    }

    pub fn setAsyncIo(self: *SettingsWatcher, io: Io) void {
        self.async_io = io;
    }

    pub fn setOnReload(self: *SettingsWatcher, callback: ?ReloadCallback) void {
        self.on_reload = callback;
    }

    fn requestAsyncReload(self: *SettingsWatcher) void {
        const async_io = self.async_io orelse return;
        if (self.reload_job != null) {
            self.reload_pending = true;
            return;
        }
        const job = self.allocator.create(AsyncReloadJob) catch return;
        job.* = .{
            .watcher = self,
            .completion = .{ .queue = self.reload_timer.queue, .context = self, .run = finishReload, .progress = true },
            .future = undefined,
            .io = async_io,
        };
        job.future = async_io.async(runAsyncReload, .{job});
        self.reload_job = job;
    }

    fn finishReload(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *SettingsWatcher = @ptrCast(@alignCast(ctx));
        const job = self.reload_job orelse return false;
        const result = job.future.await(job.io);
        self.reload_job = null;
        job.deinit(self.allocator);
        defer if (self.reload_pending) {
            self.reload_pending = false;
            self.requestAsyncReload();
        };
        switch (result) {
            .sources => |sources_value| {
                var sources = sources_value;
                defer sources.deinit();
                self.configuration_service.applySources(&sources) catch {
                    self.last_reload_failed = true;
                    return true;
                };
                self.last_reload_failed = false;
                self.reload_count += 1;
                if (self.on_reload) |callback| callback.callback(callback.context);
            },
            .err => self.last_reload_failed = true,
        }
        return true;
    }

    pub fn cancelReload(self: *SettingsWatcher) void {
        self.reload_pending = false;
        const job = self.reload_job orelse return;
        self.reload_job = null;
        job.completion.detach();
        const result = job.future.cancel(job.io);
        if (result == .sources) {
            var sources = result.sources;
            sources.deinit();
        }
        job.deinit(self.allocator);
    }

    fn onFileChanges(file_changes: files.FileChangesEvent, self: *SettingsWatcher) !void {
        for (self.subscriptions.items) |handle| {
            if (file_changes.contains(handle.resource, &.{})) {
                self.reload_timer.schedule(@import("../../../../base/common/timeCompat.zig").milliTimestamp(self.reload_timer.queue.?.io) + 100);
                return;
            }
        }
    }

    fn reload(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *SettingsWatcher = @ptrCast(@alignCast(ctx));
        if (self.async_io != null) {
            self.requestAsyncReload();
            return false;
        }
        self.configuration_service.reload() catch {
            self.last_reload_failed = true;
            return true;
        };
        self.last_reload_failed = false;
        self.reload_count += 1;
        if (self.on_reload) |callback| callback.callback(callback.context);
        return true;
    }
};

test "SettingsWatcher: an older read cannot override an explicit settings write" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const settings_path = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "settings.json" });
    defer allocator.free(settings_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"diffEditor.useInlineViewWhenSpaceIsLimited\":true}" });
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{});
    defer context.deinit();
    var window = dispatch.Queue{ .io = io };
    var disk = @import("../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    disk.attachWindow(&window);
    var files_service = @import("../../../../platform/files/common/fileService.zig").ProviderFileService.init(allocator);
    defer files_service.deinit();
    const registration = try files_service.registerProvider("file", disk.interface());
    defer registration.dispose();
    const service = try ConfigurationService.init(allocator, io, context, .{ .user_settings_paths = &.{settings_path} });
    defer service.deinit();
    service.window = &window;
    try service.watchSettings(files_service.interface(), io);
    const watcher = service.settings_watcher.?;
    const key = "diffEditor.useInlineViewWhenSpaceIsLimited";
    // Complete the old read, but leave its delivery queued until after
    // updateValue has written and reloaded the newer file.
    watcher.requestAsyncReload();
    const job = watcher.reload_job orelse return error.MissingReload;
    try std.testing.expect(job.future.await(io) == .sources);
    const ready = job.completion.at orelse return error.MissingCompletion;
    try service.updateValue(key, .{ .bool = false }, .USER);
    try std.testing.expectEqual(false, service.interface().getBool(key, true));
    // Watch setup can have queued its own readiness notification first.
    while (watcher.reload_job != null and window.nextTimeout(ready, 1) == 0) _ = try window.dispatchChecked(ready);
    try std.testing.expect(watcher.reload_job == null);
    try std.testing.expectEqual(false, service.interface().getBool(key, true));
}

test "SettingsWatcher: reloads when a settings file changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecode");

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..root_len];
    const settings_path = try std.fs.path.join(allocator, &.{ root, ".minecode", "settings.json" });
    defer allocator.free(settings_path);

    var file = try tmp.dir.createFile(io, ".minecode/settings.json", .{});
    try file.writeStreamingAll(io, "{\"editor.tabSize\": 2}");
    file.close(io);

    const context = try @import("../../workspaces/common/workspaceContextService.zig").WorkspaceContextService.initWithFolders(
        allocator,
        "test",
        &.{root},
    );
    defer context.deinit();
    const service = try ConfigurationService.init(allocator, io, context, .{});
    defer service.deinit();

    var window = dispatch.Queue{ .io = std.testing.io };
    var disk = @import("../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    disk.attachWindow(&window);
    var file_service = @import("../../../../platform/files/common/fileService.zig").ProviderFileService.init(allocator);
    defer file_service.deinit();
    const registration = try file_service.registerProvider("file", disk.interface());
    defer registration.dispose();
    const watcher = try SettingsWatcher.init(allocator, io, service, file_service.interface(), &window);
    defer watcher.deinit();

    const ready_by = std.Io.Timestamp.now(io, .real).toMilliseconds() + 3000;
    while (!disk.isWatchReady() and std.Io.Timestamp.now(io, .real).toMilliseconds() < ready_by) {
        _ = window.dispatch(std.Io.Timestamp.now(io, .real).toMilliseconds());
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(disk.isWatchReady());
    var file_write = try tmp.dir.createFile(io, ".minecode/settings.json", .{ .truncate = true });
    try file_write.writeStreamingAll(io, "{\"editor.tabSize\": 6}");
    file_write.close(io);

    const deadline = std.Io.Timestamp.now(io, .real).toMilliseconds() + 3000;
    while (std.Io.Timestamp.now(io, .real).toMilliseconds() < deadline and watcher.reload_count == 0) {
        _ = window.dispatch(std.Io.Timestamp.now(io, .real).toMilliseconds());
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(watcher.reload_count > 0);
    try std.testing.expectEqual(@as(i64, 6), service.getValue("editor.tabSize", .{ .resource = settings_path }).?.integer);
}
