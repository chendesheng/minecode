// Port of client activation and settings in `extensions/json-language-features/client/src/jsonClient.ts`.
//
// Adapts the built-in `json-language-features` activation lifecycle to the
// native workbench window dispatcher: starts the in-process JSON client off
// the window thread on first `json`/`jsonc`/`snippets` document open and
// maps `json.schemas` + workspace trust + built-in task schemas into the
// client.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Subscription = @import("../../../../vs/base/common/event.zig").SignalSubscription;
const models = @import("../../../../vs/editor/common/services/modelService.zig");
const LanguageActivation = @import("../../../../vs/workbench/services/language/common/languageService.zig").LanguageActivation;
const files = @import("../../../../vs/platform/files/common/files.zig");
const dispatch = @import("../../../../vs/base/common/windowDispatch.zig");
const std_uri = @import("../../../../vs/base/common/stdUri.zig");
const configuration = @import("../../../../vs/platform/configuration/common/configuration.zig");
const configuration_registry = @import("../../../../vs/platform/configuration/common/configurationRegistry.zig");
const workspace_context = @import("../../../../vs/workbench/services/workspaces/common/workspaceContextService.zig");
const instantiation = @import("../../../../vs/platform/instantiation/common/instantiationService.zig");
const trust_mod = @import("../../../../vs/platform/workspace/common/workspaceTrust.zig");
const json_language = @import("../../../../vs/workbench/services/language/common/jsonLanguageClient.zig");
const json_features_mod = @import("../../../../vs/workbench/services/language/common/jsonLanguageFeatures.zig");
const json_settings = @import("../../../../vs/workbench/services/language/common/jsonLanguageSettings.zig");
const task_schema = @import("../../../../vs/workbench/contrib/tasks/common/taskSchema.zig");

pub const JsonLanguageRuntime = struct {
    allocator: Allocator,
    trust: trust_mod.IWorkspaceTrustManagementService,
    worker_io: Io,
    window_events: *dispatch.Queue,
    workspace: *workspace_context.WorkspaceContextService,
    model_service: models.IModelService,
    settings: configuration.IConfigurationService,
    registry: *configuration_registry.ConfigurationRegistry,
    client: ?*json_language.Client = null,
    features: ?*json_features_mod.JsonLanguageFeatures = null,
    activation: ?*Activation = null,
    file_listener: ?Subscription = null,
    configuration_listener: ?Subscription = null,
    workspace_listener: ?Subscription = null,
    trust_listener: ?Subscription = null,

    languages: ?LanguageActivation = null,

    // The embedded extension observes shared documents instead of creating
    // a Node client. observeDocuments also delivers models opened by restore.
    pub fn startClient(accessor: @import("../../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor, self: *JsonLanguageRuntime, worker_io: Io) !void {
        const owner = try accessor.get(instantiation.instantiation_service_id);
        const service = try accessor.get(files.file_service_id);
        self.* = .{
            .allocator = owner.allocator,
            .worker_io = worker_io,
            .window_events = owner.idle_queue orelse return error.MissingWindowQueue,
            .workspace = try accessor.get(workspace_context.workspace_context_service_id),
            .trust = (try accessor.get(trust_mod.workspace_trust_management_service_id)).*,
            .model_service = (try accessor.get(models.model_service_id)).*,
            .settings = (try accessor.get(configuration.configuration_service_id)).*,
            .registry = try accessor.get(configuration_registry.configuration_registry_id),
        };
        errdefer self.detach();
        self.file_listener = try service.on_did_files_change.listenDisposable(self, onDidFilesChange);
        if (self.settings.on_did_change_configuration) |event| {
            self.configuration_listener = try event.listenDisposable(self, onConfigurationChanged);
        }
        self.workspace_listener = try self.workspace.on_did_change_workspace_folders.listenSignal(self, onWorkspaceFoldersChanged);
        if (self.trust.on_did_change_trust) |changes| self.trust_listener = try changes.listenDisposable(self, onDidChangeTrust);
        self.languages = .{ .allocator = self.allocator, .context = self, .on_language = onLanguage };
        try self.languages.?.attach(self.model_service);
    }

    pub fn registerProviders(
        self: *JsonLanguageRuntime,
        language: *@import("../../../../vs/editor/common/services/languageFeaturesService.zig").LanguageFeaturesService,
        markers: *@import("../../../../vs/platform/markers/common/markerService.zig").MarkerService,
    ) !void {
        const features = try json_features_mod.JsonLanguageFeatures.create(self.allocator, language, markers);
        errdefer features.deinit();
        if (self.client) |client| features.setClient(client);
        features.model_added = try @import("../../../../vs/workbench/api/browser/mainThreadDocumentsAndEditors.zig").observeDocuments(
            self.model_service,
            self.allocator,
            features,
            json_features_mod.JsonLanguageFeatures.attachDocument,
        );
        self.features = features;
    }

    pub fn unregisterProviders(self: *JsonLanguageRuntime) void {
        if (self.features) |features| features.deinit();
        self.features = null;
    }

    fn stopListeningForActivation(self: *JsonLanguageRuntime) void {
        if (self.languages) |*languages| languages.deinit();
        self.languages = null;
    }

    pub fn detach(self: *JsonLanguageRuntime) void {
        self.stopListeningForActivation();
        if (self.trust_listener) |listener| listener.dispose();
        self.trust_listener = null;
        if (self.workspace_listener) |listener| listener.dispose();
        if (self.configuration_listener) |listener| listener.dispose();
        if (self.file_listener) |listener| listener.dispose();
        self.workspace_listener = null;
        self.configuration_listener = null;
        self.file_listener = null;
        self.cancelActivation();
        if (self.features) |features| features.setClient(null);
    }

    pub fn beginShutdown(self: *JsonLanguageRuntime) void {
        if (self.client) |client| client.beginShutdown();
    }

    // Outstanding editor requests retain the worker through editor disposal.
    pub fn deinit(self: *JsonLanguageRuntime) void {
        self.detach();
        self.unregisterProviders();
        if (self.client) |client| client.deinit();
        self.client = null;
    }

    // workspace.onDidGrantWorkspaceTrust triggers validation. The embedded
    // client also needs the new policy before it rechecks open documents.
    fn onDidChangeTrust(trusted: bool, self: *JsonLanguageRuntime) !void {
        if (trusted) self.configure();
    }

    fn onWorkspaceFoldersChanged(self: *JsonLanguageRuntime) !void {
        self.configure();
    }

    fn onConfigurationChanged(change: configuration.Change, self: *JsonLanguageRuntime) !void {
        if ((change.source == .DEFAULT and change.keys.len == 0) or
            configuration.affectsConfiguration(change, "json") or
            configuration.affectsConfiguration(change, "http") or
            configuration.affectsConfiguration(change, "editor.foldingMaximumRegions") or
            configuration.affectsConfiguration(change, "editor.colorDecoratorsLimit"))
        {
            self.configure();
        }
    }

    // As in jsonClient.ts, deliver encoded schema URIs to the client.
    // The embedded service invalidates JSON and JSONC files in a batch
    // instead of creating individual watchers for referenced schemas.
    fn onDidFilesChange(event: files.FileChangesEvent, self: *JsonLanguageRuntime) !void {
        const client = self.client orelse return;
        var uris: std.ArrayList([]const u8) = .empty;
        defer uris.deinit(self.allocator);
        for (event.changes) |change| {
            const uri = std.Uri.parse(change.resource) catch continue;
            if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) continue;
            if (std.ascii.endsWithIgnoreCase(change.resource, ".json") or
                std.ascii.endsWithIgnoreCase(change.resource, ".jsonc"))
            {
                try uris.append(self.allocator, change.resource);
            }
        }
        if (uris.items.len == 0) return;
        client.notifySchemaContentChanged(uris.items) catch {};
        if (self.features) |features| features.refreshDiagnostics();
    }

    fn configure(self: *JsonLanguageRuntime) void {
        const client = self.client orelse return;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var folder_uris: std.ArrayListUnmanaged([]const u8) = .empty;
        for (self.workspace.getWorkspace().folders.items) |folder| {
            const uri = std_uri.encodedResource(alloc, .{
                .scheme = "file",
                .path = .{ .raw = folder.resource },
            }) catch continue;
            folder_uris.append(alloc, uri) catch continue;
        }
        const trusted = self.trust.isWorkspaceTrusted();
        const built_in_task_schema = task_schema.setting(alloc) catch null;
        const extra_schemas = if (built_in_task_schema) |schema|
            &[_]json_language.JsonSchemaSetting{schema}
        else
            &[_]json_language.JsonSchemaSetting{};
        const mapped = json_settings.mapFromConfiguration(
            alloc,
            self.settings,
            folder_uris.items,
            trusted,
            self.registry,
            extra_schemas,
        ) catch return;
        client.configure(mapped.options, mapped.schemas, mapped.policy) catch return;
        if (self.features) |features| features.refreshDiagnostics();
    }

    /// Lazily activates the in-process JSON language service on the first
    /// `json`, `jsonc`, or `snippets` document, running initialization off the
    /// window thread via the window-dispatcher path.
    fn onLanguage(context: *anyopaque, language_id: []const u8) void {
        const self: *JsonLanguageRuntime = @ptrCast(@alignCast(context));
        if (self.client != null or self.activation != null) return;
        if (!json_features_mod.isJsonLanguage(language_id)) return;
        const job = self.allocator.create(Activation) catch return;
        job.* = .{
            .owner = self,
            .completion = .{
                .queue = self.window_events,
                .context = job,
                .run = Activation.complete,
                .progress = true,
            },
        };
        job.future = self.window_events.io.concurrent(Activation.run, .{job}) catch {
            self.allocator.destroy(job);
            return;
        };
        self.activation = job;
    }

    fn cancelActivation(self: *JsonLanguageRuntime) void {
        const job = self.activation orelse return;
        self.activation = null;
        job.cancel();
    }

    const Activation = struct {
        owner: *JsonLanguageRuntime,
        result: ?*json_language.Client = null,
        completion: dispatch.Task,
        future: Io.Future(void) = undefined,

        fn run(self: *Activation) void {
            defer self.completion.post();
            self.result = dispatch.workerCall(
                self.completion.queue.?.io,
                json_language.Client.start,
                .{ self.owner.allocator, self.owner.worker_io },
            ) catch null;
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *Activation = @ptrCast(@alignCast(context));
            const owner = self.owner;
            self.future.await(self.completion.queue.?.io);
            owner.activation = null;
            const client = self.result;
            owner.allocator.destroy(self);
            if (client) |started| {
                if (owner.client != null) {
                    started.deinit();
                    return false;
                }
                started.attachWindow(owner.window_events);
                owner.stopListeningForActivation();
                owner.client = started;
                if (owner.features) |features| features.setClient(started);
                owner.configure();
                // Returning true requests presentation through Queue.dispatchChecked.
                return true;
            }
            return false;
        }

        fn cancel(self: *Activation) void {
            self.completion.detach();
            self.future.cancel(self.completion.queue.?.io);
            if (self.result) |client| client.deinit();
            self.owner.allocator.destroy(self);
        }
    };
};
