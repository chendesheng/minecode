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

pub const Services = struct {
    symbols: *@import("../../../vs/workbench/contrib/search/common/search.zig").WorkspaceSymbolProviderRegistry,
    notifications: @import("../../../vs/platform/notification/common/notification.zig").INotificationService,
    working_copy_file: @import("../../../vs/workbench/services/workingCopy/common/workingCopyFileService.zig").IWorkingCopyFileService,
    dialogs: @import("../../../vs/platform/dialogs/common/dialogs.zig").IDialogService,
    bulk_edit: @import("../../../vs/editor/browser/services/bulkEditService.zig").IBulkEditService,
    models: @import("../../../vs/editor/common/services/modelService.zig").IModelService,
    commands: *Commands,
    instantiation: *Instantiation,
    references: refs.Host,
};

pub const Registration = struct {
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
