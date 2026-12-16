// Lazy JSON language-service activation and schema configuration controller.
//
// Adapts the built-in `json-language-features` activation lifecycle to the
// native workbench window dispatcher: starts the in-process JSON client off
// the window thread on first `json`/`jsonc`/`snippets` document open and
// maps `json.schemas` + workspace trust + built-in task schemas into the
// client.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const files = @import("../../platform/files/common/files.zig");
const dispatch = @import("../../base/common/windowDispatch.zig");
const std_uri = @import("../../base/common/stdUri.zig");
const configuration = @import("../../platform/configuration/common/configuration.zig");
const ConfigurationService = @import("../services/configuration/browser/configurationService.zig").ConfigurationService;
const WorkspaceContextService = @import("../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const WorkspaceTrust = @import("../services/workspaces/common/workspaceTrust.zig").WorkspaceTrustManagementService;
const json_language = @import("../services/language/common/jsonLanguageClient.zig");
const json_features_mod = @import("../services/language/common/jsonLanguageFeatures.zig");
const json_settings = @import("../services/language/common/jsonLanguageSettings.zig");
const task_schema = @import("../contrib/tasks/common/taskSchema.zig");

pub const JsonLanguageRuntime = struct {
    allocator: Allocator,
    io: Io,
    worker_io: Io,
    window_events: *dispatch.Queue,
    workspace: *WorkspaceContextService,
    configuration_api: *configuration.IConfigurationService,
    configuration_slot: *?*ConfigurationService,
    client_slot: *?*json_language.Client,
    features_slot: *?*json_features_mod.JsonLanguageFeatures,
    request_frame_context: *anyopaque,
    request_frame: *const fn (context: *anyopaque) void,
    activation: ?*Activation = null,
    file_listener: ?@import("../../base/common/event.zig").SignalSubscription = null,

    pub fn watchSchemas(self: *JsonLanguageRuntime, service: files.IFileService) !void {
        self.file_listener = try service.on_did_files_change.listenDisposable(self, onDidFilesChange);
    }

    pub fn stopWatchingSchemas(self: *JsonLanguageRuntime) void {
        if (self.file_listener) |listener| listener.dispose();
        self.file_listener = null;
    }

    // As in jsonClient.ts, deliver encoded schema URIs to the client.
    // The embedded service invalidates JSON and JSONC files in a batch
    // instead of creating individual watchers for referenced schemas.
    fn onDidFilesChange(event: files.FileChangesEvent, self: *JsonLanguageRuntime) !void {
        const client = self.client_slot.* orelse return;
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
        if (self.features_slot.*) |features| features.refreshDiagnostics();
    }

    pub fn isJsonLanguage(language_id: []const u8) bool {
        return std.mem.eql(u8, language_id, "json") or
            std.mem.eql(u8, language_id, "jsonc") or
            std.mem.eql(u8, language_id, "snippets");
    }

    pub fn jsonSchemasValue(self: *const JsonLanguageRuntime) ?*const std.json.Value {
        const config = self.configuration_slot.* orelse return null;
        return config.getValue("json.schemas", .{});
    }

    pub fn configure(self: *JsonLanguageRuntime) void {
        const client = self.client_slot.* orelse return;
        const config_service = self.configuration_slot.* orelse return;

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
        const trusted = (WorkspaceTrust{ .io = self.io, .workspace = self.workspace }).isWorkspaceTrusted();
        const built_in_task_schema = task_schema.setting(alloc) catch null;
        const extra_schemas = if (built_in_task_schema) |schema|
            &[_]json_language.JsonSchemaSetting{schema}
        else
            &[_]json_language.JsonSchemaSetting{};
        const mapped = json_settings.mapFromConfiguration(
            alloc,
            self.configuration_api.*,
            folder_uris.items,
            trusted,
            config_service.registry,
            extra_schemas,
        ) catch return;
        client.configure(mapped.options, mapped.schemas, mapped.policy) catch return;
        if (self.features_slot.*) |features| features.refreshDiagnostics();
    }

    /// Lazily activates the in-process JSON language service on the first
    /// `json`, `jsonc`, or `snippets` document, running initialization off the
    /// window thread via the window-dispatcher path.
    pub fn maybeStart(self: *JsonLanguageRuntime, language_id: []const u8) void {
        if (self.client_slot.* != null or self.activation != null) return;
        if (!isJsonLanguage(language_id)) return;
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

    pub fn cancelActivation(self: *JsonLanguageRuntime) void {
        const job = self.activation orelse return;
        self.activation = null;
        job.cancel();
    }

    pub fn setClient(self: *JsonLanguageRuntime, client: ?*json_language.Client) void {
        if (self.client_slot.* != client) {
            if (self.client_slot.*) |previous| {
                previous.attachWindow(null);
                previous.deinit();
            }
            if (client) |value| value.attachWindow(self.window_events);
        }
        self.client_slot.* = client;
        if (self.features_slot.*) |features| features.setClient(client);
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
                if (owner.client_slot.* != null) {
                    started.deinit();
                    return false;
                }
                owner.setClient(started);
                owner.configure();
                owner.request_frame(owner.request_frame_context);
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
