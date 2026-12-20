// Port of registerMarkdownLanguageFeatures in extensions/markdown-language-features/src/extension.shared.ts.
// The embedded language client binds native service interfaces directly. Its
// commands, workspace symbols and rename listener share an activation lifetime.
const std = @import("std");
const refs = @import("languageFeatures/fileReferences.zig");
const links = @import("languageFeatures/linkUpdater.zig");
const symbols = @import("client/markdownWorkspaceSymbols.zig");
const Commands = @import("../../../vs/workbench/browser/commands.zig").CommandRegistry;
const Instantiation = @import("../../../vs/platform/instantiation/common/instantiationService.zig").InstantiationService;
const Adapter = @import("client/markdownWorkbenchAdapter.zig").MarkdownWorkbenchAdapter;
const Disposable = @import("../../../vs/base/common/lifecycle.zig").IDisposable;

const Features = @import("../../../vs/workbench/services/language/common/markdownLanguageFeatures.zig").MarkdownLanguageFeatures;
const Accessor = @import("../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Symbols = @import("../../../vs/workbench/contrib/search/common/search.zig").WorkspaceSymbolProviderRegistry;

/// Native inputs for the embedded client and registries exposed through the
/// extension API upstream. The adapter must stay at its activation address.
pub const Activation = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    worker_io: std.Io,
    window: *@import("../../../vs/base/common/windowDispatch.zig").Queue,
    language: *@import("../../../vs/editor/common/services/languageFeaturesService.zig").LanguageFeaturesService,
    commands: *Commands,
};

pub const Extension = struct {
    adapter: Adapter,
    registration: ?Registration,

    pub fn activate(accessor: Accessor, self: *Extension, options: Activation) !void {
        const client = try Features.create(options.allocator, options.language, options.worker_io, options.window);
        errdefer client.deinit();
        self.adapter = .{
            .allocator = options.allocator,
            .io = options.io,
            .features = client,
            .commands = &options.commands.platform,
            .workspace = try accessor.get(@import("../../../vs/workbench/services/workspaces/common/workspaceContextService.zig").workspace_context_service_id),
            .configuration_api = (try accessor.get(@import("../../../vs/platform/configuration/common/configuration.zig").configuration_service_id)).*,
            .file_service_api = (try accessor.get(@import("../../../vs/platform/files/common/files.zig").file_service_id)).*,
            .marker_service = try accessor.get(@import("../../../vs/platform/markers/common/markerService.zig").marker_service_id),
            .editors = (try accessor.get(@import("../../../vs/editor/browser/services/codeEditorService.zig").code_editor_service_id)).*,
        };
        try self.adapter.attach();
        errdefer self.adapter.detach();
        const models = try accessor.get(@import("../../../vs/editor/common/services/modelService.zig").model_service_id);
        client.model_added = try @import("../../../vs/workbench/api/browser/mainThreadDocumentsAndEditors.zig").observeDocuments(
            models.*,
            options.allocator,
            client,
            Features.attachDocument,
        );
        self.registration = @as(Registration, undefined);
        try self.registration.?.registerMarkdownLanguageFeatures(&self.adapter, .{
            .commands = options.commands,
            .symbols = try accessor.get(@import("../../../vs/workbench/contrib/search/common/search.zig").workspace_symbol_registry_id),
            .instantiation = try accessor.get(@import("../../../vs/platform/instantiation/common/instantiationService.zig").instantiation_service_id),
            .notifications = (try accessor.get(@import("../../../vs/platform/notification/common/notification.zig").notification_service_id)).*,
            .working_copy_file = (try accessor.get(@import("../../../vs/workbench/services/workingCopy/common/workingCopyFileService.zig").working_copy_file_service_id)).*,
            .bulk_edit = (try accessor.get(@import("../../../vs/editor/browser/services/bulkEditService.zig").bulk_edit_service_id)).*,
            .dialogs = (try accessor.get(@import("../../../vs/platform/dialogs/common/dialogs.zig").dialog_service_id)).*,
            .models = models.*,
            .references = .{ .context = &self.adapter, .active_resource = Adapter.activeResource, .show_references = Adapter.showFileReferences },
        });
    }

    pub fn getClient(self: *Extension) !*@import("../../../vs/workbench/services/language/common/markdownLanguageClient.zig").Client {
        try self.adapter.features.ensureClient();
        return self.adapter.features.client.?;
    }

    /// Commands and providers go away before the editor and its registries.
    /// Keep the worker alive while pending editor requests are cancelled.
    pub fn deactivate(self: *Extension) void {
        const registration = if (self.registration) |*r| r else return;
        registration.deinit();
        self.registration = null;
        self.adapter.detach();
        self.adapter.features.detach();
    }

    pub fn beginShutdown(self: *Extension) void {
        if (self.adapter.features.client) |client| client.beginShutdown();
    }

    pub fn deinit(self: *Extension) void {
        self.deactivate();
        self.adapter.features.deinit();
    }
};

const Services = struct {
    symbols: *Symbols,
    notifications: @import("../../../vs/platform/notification/common/notification.zig").INotificationService,
    working_copy_file: @import("../../../vs/workbench/services/workingCopy/common/workingCopyFileService.zig").IWorkingCopyFileService,
    dialogs: @import("../../../vs/platform/dialogs/common/dialogs.zig").IDialogService,
    bulk_edit: @import("../../../vs/editor/browser/services/bulkEditService.zig").IBulkEditService,
    models: @import("../../../vs/editor/common/services/modelService.zig").IModelService,
    commands: *Commands,
    instantiation: *Instantiation,
    references: refs.Host,
};

const Registration = struct {
    commands: *Commands,
    file_references: *refs.Command,
    edits: links.FeaturesEditsProvider,
    updater: *links.UpdateLinksOnFileRenameHandler,
    provider: *symbols.Provider,
    registration: Disposable,

    pub fn registerMarkdownLanguageFeatures(self: *Registration, adapter: *Adapter, services: Services) !void {
        const allocator = adapter.allocator;
        self.commands = services.commands;
        self.provider = try symbols.Provider.create(allocator, adapter.features);
        errdefer self.provider.deinit();
        self.registration = try services.symbols.register(self.provider.interface());
        errdefer self.registration.dispose();
        self.file_references = try refs.Command.create(allocator, adapter.features, services.notifications, services.references);
        errdefer self.file_references.deinit();
        try self.commands.registerEditorAction(services.instantiation, self.file_references.actionDescriptor());
        errdefer self.commands.unregister(refs.id);
        self.edits = .{ .features = adapter.features };
        self.updater = try links.UpdateLinksOnFileRenameHandler.create(allocator, .{
            .working_copy_file = services.working_copy_file,
            .files = adapter.file_service_api,
            .bulk_edit = services.bulk_edit,
            .dialogs = services.dialogs,
            .configuration = adapter.configuration_api,
            .models = services.models,
            .edits = self.edits.interface(),
        });
    }
    pub fn deinit(self: *Registration) void {
        self.updater.deinit();
        self.commands.unregister(refs.id);
        self.file_references.deinit();
        self.registration.dispose();
        self.provider.deinit();
    }
};

pub fn registerConfiguration(registry: *@import("../../../vs/platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry) !void {
    try registry.registerConfiguration("markdown", &@import("markdownConfiguration.zig").properties);
}
