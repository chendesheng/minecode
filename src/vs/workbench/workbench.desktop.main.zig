// Port of the desktop-side registration composition in
// `src/vs/workbench/workbench.desktop.main.ts`. Minecode's shared
// registrations live in `workbench.common.main.zig`; this module is the entry
// point a desktop window uses so shared and desktop-only registrations have
// their pinned owners without constructing a live window.
const std = @import("std");
const builtin = @import("builtin");
const ServiceCollection = @import("../platform/instantiation/common/serviceCollection.zig").ServiceCollection;
const CommandRegistry = @import("browser/commands.zig").CommandRegistry;
const InstantiationService = @import("../platform/instantiation/common/instantiationService.zig").InstantiationService;
const BuiltinExtensionHost = @import("api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const VimRuntime = @import("../../extensions/vim/src/vimRuntime.zig").VimRuntime;
const HelixRuntime = @import("../../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const ModalListNavigation = @import("contrib/vim/browser/vimListKeybindings.zig").ModalListNavigation;
const common = @import("workbench.common.main.zig");
const desktop_contribution = @import("electron-browser/desktop.contribution.zig");
const FocusHintsController = @import("contrib/hints/browser/focusHintsController.zig").Controller;
const markdown = @import("../../extensions/markdown-language-features/src/extension.shared.zig");
const JsonLanguageRuntime = @import("../../extensions/json-language-features/client/src/jsonClient.zig").JsonLanguageRuntime;
const desktop_keybindings = @import("electron-browser/desktopKeybindings.zig");

/// Shared descriptors are installed first, followed by the desktop imports.
pub fn createServices(allocator: std.mem.Allocator) !ServiceCollection {
    var services = try common.createServices(allocator);
    errdefer services.deinit();
    var singletons = @import("../platform/instantiation/common/extensions.zig").SingletonRegistry.init(allocator);
    defer singletons.deinit();
    try @import("../platform/extensionResourceLoader/common/extensionResourceLoaderService.zig").registerSingleton(&singletons);
    try singletons.apply(&services);
    return services;
}

/// The embedded Markdown extension contributes its manifest settings
/// even before the first Markdown document activates its client.
pub fn registerConfigurations(registry: *@import("../platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry) !void {
    try common.registerConfigurations(registry);
    try markdown.registerConfiguration(registry);
}

pub fn registerAppConfigurations(registry: *@import("../platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry) !void {
    try registerConfigurations(registry);
    try @import("../editor/common/config/editorConfigurationSchema.zig").registerDesktopFonts(registry);
}

/// Registers the desktop-only actions after the shared workbench actions.
/// POSIX job control has no Windows console equivalent and must keep Ctrl+Z
/// for the editor's undo. An embedded PTY has no shell to resume Minecode.
pub fn registerDesktopActions(commands: *CommandRegistry, instantiation: *InstantiationService, hints: *FocusHintsController, embedded_desktop: bool) !void {
    try commands.registerAction(instantiation, desktop_contribution.quit_action);
    try commands.registerAction(instantiation, hints.focusHintsAction());
    if (!embedded_desktop and builtin.os.tag != .windows) try commands.registerAction(instantiation, desktop_contribution.suspend_action);
}

/// Compiled language extensions share the workbench model service and
/// language feature registry. Each extension starts its own worker on demand.
/// Registration is transactional because activation can follow restoration.
pub const LanguageExtensions = struct {
    editor_features: ?*common.EditorFeatures = null,
    features: ?*@import("../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService = null,
    json: ?JsonLanguageRuntime = null,
    markdown_extension: ?markdown.Extension = null,

    options: Options = undefined,
    owner: ?*InstantiationService = null,

    const Accessor = @import("../platform/instantiation/common/instantiation.zig").ServicesAccessor;

    pub const Options = struct {
        io: std.Io,
        worker_io: std.Io,
    };

    pub fn start(accessor: Accessor, self: *LanguageExtensions, options: Options) !void {
        const instantiation = try accessor.get(@import("../platform/instantiation/common/instantiationService.zig").instantiation_service_id);
        self.json = @as(JsonLanguageRuntime, undefined);
        errdefer self.json = null;
        try JsonLanguageRuntime.startClient(accessor, &self.json.?, options.worker_io);
        self.options = options;
        self.owner = instantiation;
    }

    /// Shared by desktop startup and the first Markdown preview link.
    pub fn enable(self: *LanguageExtensions) !void {
        const owner = self.owner orelse return error.LanguageFeaturesUnavailable;
        if (self.editor_features != null) return;
        try owner.invokeFunction(activate, .{self});
    }

    fn activate(accessor: Accessor, self: *LanguageExtensions) !void {
        if (self.editor_features != null) return;
        const instantiation = self.owner orelse return error.LanguageFeaturesUnavailable;
        const io = self.options.io;
        const worker_io = self.options.worker_io;
        const window = instantiation.idle_queue orelse return error.MissingWindowQueue;
        const providers = try common.createEditorFeatures(accessor, instantiation.allocator, io);
        errdefer providers.deinit();
        const json = if (self.json) |*client| client else return error.LanguageFeaturesUnavailable;
        try json.registerProviders(providers.features, providers.markers);
        errdefer json.unregisterProviders();
        self.markdown_extension = @as(markdown.Extension, undefined);
        errdefer self.markdown_extension = null;
        try markdown.Extension.activate(accessor, &self.markdown_extension.?, .{
            .allocator = providers.allocator,
            .io = io,
            .worker_io = worker_io,
            .window = window,
            .language = providers.features,
            .commands = try accessor.get(@import("browser/commands.zig").commands_id),
        });
        errdefer self.markdown_extension.?.deinit();
        try common.EditorFeatures.registerServices(accessor, providers);
        self.editor_features = providers;
        self.features = providers.features;
    }

    pub fn markdownClient(context: *anyopaque) !*@import("services/language/common/markdownLanguageClient.zig").Client {
        const self: *LanguageExtensions = @ptrCast(@alignCast(context));
        try self.enable();
        const extension = if (self.markdown_extension) |*ext| ext else return error.LanguageFeaturesUnavailable;
        return extension.getClient();
    }

    pub fn stopListening(self: *LanguageExtensions) void {
        self.owner = null;
        if (self.json) |*client| client.detach();
    }

    pub fn beginShutdown(self: *LanguageExtensions) void {
        if (self.json) |*client| client.beginShutdown();
        if (self.markdown_extension) |*extension| extension.beginShutdown();
    }

    pub fn shutdown(self: *LanguageExtensions) void {
        if (self.editor_features) |providers| providers.shutdown();
    }

    pub fn deactivate(self: *LanguageExtensions) void {
        if (self.markdown_extension) |*extension| extension.deactivate();
        if (self.json) |*client| client.unregisterProviders();
    }

    // Keep workers alive until editor controllers have cancelled requests.
    pub fn deinit(self: *LanguageExtensions) void {
        if (self.json) |*client| client.deinit();
        self.json = null;
        if (self.markdown_extension) |*extension| extension.deinit();
        self.markdown_extension = null;
    }

    pub fn disposeProviders(self: *LanguageExtensions) void {
        if (self.editor_features) |providers| providers.deinit();
        self.editor_features = null;
        self.features = null;
    }
};

/// Compiled workspace extensions with "*" activation. The desktop
/// supplies the order declared by the extension manifests. Git depends
/// on git-base. The host owns activation and reverse-order disposal.
pub const WorkspaceExtensions = struct {
    const git_main = @import("../../extensions/git/src/main.zig");
    const GitBaseExtension = @import("../../extensions/git-base/src/extension.zig").GitBaseExtension;
    const Accessor = @import("../platform/instantiation/common/instantiation.zig").ServicesAccessor;

    git: git_main.GitExtension = undefined,
    git_base: ?GitBaseExtension = null,

    pub fn activate(self: *WorkspaceExtensions, instantiation: *InstantiationService, host: *BuiltinExtensionHost, environment: ?git_main.Environment) !void {
        try instantiation.invokeFunction(register, .{ self, host, environment });
        host.activate();
    }

    fn register(accessor: Accessor, self: *WorkspaceExtensions, host: *BuiltinExtensionHost, environment: ?git_main.Environment) !void {
        // A second startup activation reuses the same registrations. Reject
        // a different owner rather than replacing an active extension.
        const extension = self.git.interface();
        if (host.extensions.get(extension.id)) |existing| {
            if (existing.context != extension.context) return error.DuplicateBuiltinExtension;
            return;
        }
        try git_main.bindServices(accessor, &self.git, environment);
        // Minimal windows can omit editor language services.
        const languages = accessor.get(@import("../editor/common/services/languageFeatures.zig").language_features_service_id) catch |err| switch (err) {
            error.UnknownService => null,
            else => return err,
        };
        if (languages) |features| {
            if (self.git_base == null) {
                self.git_base = .{ .features = features };
                errdefer self.git_base = null;
                try host.registerBuiltin(self.git_base.?.interface());
            }
        }
        try host.registerBuiltin(extension);
    }
};

/// Minecode compiles both modal extensions into the desktop. Register
/// their commands even when disabled. Activate after editor restoration
/// so the chosen extension can bind its initial selection and cursor.
pub const ModalExtensions = struct {
    vim: *VimRuntime,
    helix: *HelixRuntime,
    list_navigation: ?*ModalListNavigation,

    pub fn activate(host: *BuiltinExtensionHost) !ModalExtensions {
        const vim = try VimRuntime.init(host.allocator, host);
        errdefer vim.deinit();
        const helix = try HelixRuntime.init(host.allocator, host);
        errdefer helix.deinit();
        vim.setOnEnable(.{ .context = helix, .on_enable = HelixRuntime.disableOnVimEnable });
        helix.setOnEnable(.{ .context = vim, .on_enable = VimRuntime.disableOnHelixEnable });

        const workspace = host.context.workspace;
        const vim_enabled = workspace.getBool("vim.enabled", false);
        if (workspace.getBool("helix.enabled", false)) {
            if (vim_enabled) vim.setEnabledPersistent(false) catch {};
            try helix.enable();
            if (vim_enabled) {
                if (host.context.editors.activeTextEditor()) |editor| editor.setMessage("Only one modal mode can be active; Helix takes precedence");
            }
        } else if (vim_enabled) {
            try vim.enable();
        }
        const navigation = if (host.context.context_keys) |keys|
            try ModalListNavigation.init(host.allocator, keys, host.services.configuration)
        else
            null;
        return .{ .vim = vim, .helix = helix, .list_navigation = navigation };
    }

    pub fn deinit(self: ModalExtensions) void {
        if (self.list_navigation) |navigation| navigation.deinit();
        self.helix.deinit();
        self.vim.deinit();
    }
};

/// Desktop workbench tab and global keybinding rules.
pub const global_keybinding_rules = desktop_keybindings.global_keybinding_rules;
