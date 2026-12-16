// Port of vscode/extensions/git/src/main.ts. The compiled extension uses
// window services directly, without a second extension-host SCM provider.
// The compiled extension allocates its model, commands and filesystem at a
// stable address before action registration. Activation enables discovery
// and registers the provider after workspace restoration.
const std = @import("std");
const api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const workspace = @import("../../../vs/workbench/services/workspaces/common/workspaceContextService.zig");
const trust = @import("../../../vs/workbench/services/workspaces/common/workspaceTrust.zig");

const dialogs = @import("../../../vs/platform/dialogs/common/dialogs.zig");
const files = @import("../../../vs/platform/files/common/files.zig");
const editor = @import("../../../vs/workbench/services/editor/common/editorService.zig");
const config = @import("../../../vs/platform/configuration/common/configuration.zig");
const CommandContribution = @import("commands.zig").CommandContribution;
const scm_common = @import("../../../vs/workbench/contrib/scm/common/scm.zig");
const SCMContribution = @import("../../../vs/workbench/contrib/scm/browser/scm.contribution.zig").SCMContribution;
const Model = @import("model.zig").Model;
const Request = @import("model.zig").RepositoryOpenRequest;
const repository = @import("repository.zig");
const Repository = repository.Repository;
const FileSystem = @import("fileSystemProvider.zig").GitFileSystemProvider;

const GitBaseExtension = @import("../../git-base/src/extension.zig").GitBaseExtension;
const BuiltinHost = @import("../../../vs/workbench/api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const language_features = @import("../../../vs/editor/common/services/languageFeatures.zig");

pub const Environment = struct {
    environ: std.process.Environ,
    map: *const std.process.Environ.Map,
};

/// Compiled-in equivalent of activating git-base before vscode.git.
/// The extension host owns deactivation and provider disposables.
fn registerBuiltins(accessor: @import("../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor, extension: *GitExtension, environment: ?Environment) !void {
    const host = extension.builtin_host;
    extension.views = try accessor.get(scm_common.scm_view_service_id);
    extension.workspace = try accessor.get(workspace.workspace_context_service_id);
    extension.trust_requests = (try accessor.get(@import("../../../vs/platform/workspace/common/workspaceTrust.zig").workspace_trust_request_service_id)).*;
    extension.editors = (try accessor.get(editor.editor_service_id)).*;
    extension.file_service = (try accessor.get(files.file_service_id)).*;
    extension.options = .{
        .io = extension.commands.io,
        .window = extension.window,
        .host_service = (try accessor.get(@import("../../../vs/workbench/services/host/browser/host.zig").host_service_id)).*,
        .context_keys = (try accessor.get(@import("../../../vs/platform/contextkey/common/contextkey.zig").context_key_service_id)).*,
        .host = .{
            .context = extension,
            .helpers = if (environment) |env| .{
                .environ = env.environ,
                .map = env.map,
                .editors = extension.editors,
                .input = extension.commands.quick_input,
            } else null,
        },
        .notifications = (try accessor.get(@import("../../../vs/platform/notification/common/notification.zig").notification_service_id)).*,
        .on_disabled = GitExtension.onDisabled,
        .on_disabled_context = extension,
    };
    // Minimal windows can omit editor language services.
    const languages = accessor.get(language_features.language_features_service_id) catch |err| switch (err) {
        error.UnknownService => null,
        else => return err,
    };
    if (languages) |features| {
        extension.base = .{ .features = features };
        try host.registerBuiltin(extension.base.?.interface());
    }
    try host.registerBuiltin(extension.interface());
    host.activate();
}

pub const GitExtension = struct {
    base: ?GitBaseExtension = null,
    model: Model,
    commands: CommandContribution,
    provider: FileSystem,
    scm: *SCMContribution,
    builtin_host: *BuiltinHost,
    window: *@import("../../../vs/base/common/windowDispatch.zig").Queue,
    trust: trust.WorkspaceTrustManagementService,
    open_documents: FileSystem.OpenDocuments,
    // Supplied by the extension host at registration.
    views: *scm_common.ISCMViewService = undefined,
    workspace: *workspace.WorkspaceContextService = undefined,
    trust_requests: @import("../../../vs/platform/workspace/common/workspaceTrust.zig").IWorkspaceTrustRequestService = undefined,
    editors: editor.IEditorService = undefined,
    file_service: files.IFileService = undefined,
    options: Model.OpenOptions = undefined,
    prompts: std.StringHashMapUnmanaged(*Prompt) = .empty,
    enabled: bool = false,

    pub const Options = struct {
        builtin_host: *BuiltinHost,
        scm: *SCMContribution,
        window: *@import("../../../vs/base/common/windowDispatch.zig").Queue,
        trust: trust.WorkspaceTrustManagementService,
        open_documents: FileSystem.OpenDocuments,
        commands: CommandContribution.Services,
    };

    /// Command registrations and the Git API borrow the model before the
    /// extension is enabled. Keep these objects stable when git.enabled flips.
    pub fn init(self: *GitExtension, allocator: std.mem.Allocator, services: Options) void {
        self.* = .{
            .model = Model.init(allocator),
            .commands = CommandContribution.init(allocator, &self.model, services.commands),
            .provider = FileSystem.init(allocator, &self.model, services.commands.snapshot_io),
            .scm = services.scm,
            .builtin_host = services.builtin_host,
            .window = services.window,
            .trust = services.trust,
            .open_documents = services.open_documents,
        };
    }

    pub fn register(self: *GitExtension, instantiation: *@import("../../../vs/platform/instantiation/common/instantiationService.zig").InstantiationService, environment: ?Environment) !void {
        try instantiation.invokeFunction(registerBuiltins, .{ self, environment });
    }

    pub fn deinit(self: *GitExtension) void {
        self.commands.deinit();
        self.provider.detachRepository();
        self.model.deinit();
        self.provider.deinit();
    }

    fn onDisabled(context: ?*anyopaque, reason: []const u8) void {
        const self: *GitExtension = @ptrCast(@alignCast(context orelse return));
        const host = self.commands.host;
        var buffer: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "Source Control disabled: {s}", .{reason}) catch return;
        host.report_status(host.context, text);
    }

    pub fn interface(self: *GitExtension) api.IBuiltinExtension {
        return .{ .context = self, .id = "vscode.git", .display_name = "Git", .version = "10.0.0", .activate_fn = activate, .deactivate_fn = deactivate };
    }

    fn activate(context: *anyopaque, _: *const api.IExtensionContext) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        self.options.host.context = self;
        self.options.host.open_change = openChange;
        self.options.scan_repository = scan;
        try self.model.bindWorkspace(self.workspace, self.editors, .{ .context = self, .open_repository = scan, .close_repository = close, .init_repository = initRepository, .configuration_changed = configure });
        try configure(self);
    }

    fn configure(context: *anyopaque) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        const enabled = if (self.model.configuration_service) |service| service.getBool("git.enabled", true) else true;
        if (self.enabled == enabled) return;
        if (!enabled) return self.stop();
        try self.provider.register(self.file_service, self.open_documents);
        self.enabled = true;
        errdefer self.stop();
        try self.model.watchActiveRepository(self.views);
        try self.model.watchWorkspace(self.file_service, self.options.window);
        try self.model.doInitialScan();
    }

    fn stop(self: *GitExtension) void {
        self.enabled = false;
        while (self.prompts.count() != 0) {
            var entries = self.prompts.valueIterator();
            const prompt = entries.next().?.*;
            if (prompt.handle) |handle| handle.cancel() else Prompt.dispose(prompt);
        }
        self.model.cancelDiscovery();
        while (self.model.repositories().len > 0) close(self, self.model.repositories()[0]);
        self.provider.unregister();
    }

    fn deactivate(context: *anyopaque) void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        self.stop();
        self.prompts.deinit(self.model.allocator);
        self.model.unbindWorkspace();
    }

    fn openChange(context: *anyopaque, provider: *Repository, resource: *repository.GitScmResource) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        try self.commands.commandsFor(provider).openChange(resource);
    }

    fn optionsForOpen(self: *GitExtension, phase: Request.OpenPhase) Model.OpenOptions {
        var options = self.options;
        options.phase = phase;
        options.configuration = self.model.configuration_service;
        return options;
    }

    fn scan(context: *anyopaque, path: []const u8) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        if (!self.enabled) return;
        try self.model.requestRepositoryOpen(path, self.optionsForOpen(.discover_root), .{ .context = self, .publish = publish });
    }

    fn initRepository(context: *anyopaque, root: []const u8, branch: []const u8) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        if (!self.enabled) return;
        var options = self.optionsForOpen(.discover_root);
        options.init_branch = branch;
        self.model.cancelRepositoryOpen(root);
        try self.model.requestRepositoryOpen(root, options, .{ .context = self, .publish = publish });
    }

    const Prompt = struct {
        owner: *GitExtension,
        arena: std.heap.ArenaAllocator,
        folder: []const u8,
        roots: std.ArrayList([]const u8) = .empty,
        handle: ?dialogs.IDialogHandle = null,

        fn addRoot(self: *Prompt, root: []const u8) !void {
            for (self.roots.items) |existing| if (std.mem.eql(u8, existing, root)) return;
            const a = self.arena.allocator();
            try self.roots.append(a, try a.dupe(u8, root));
        }

        fn complete(context: *anyopaque, choice: ?usize) void {
            const self: *Prompt = @ptrCast(@alignCast(context));
            if (choice != 0 or !self.owner.enabled) return;
            for (self.roots.items) |root| self.owner.openTrusted(root) catch {};
        }

        fn dispose(context: *anyopaque) void {
            const self: *Prompt = @ptrCast(@alignCast(context));
            const a = self.owner.model.allocator;
            _ = self.owner.prompts.remove(self.folder);
            self.arena.deinit();
            a.destroy(self);
        }
    };

    fn publish(context: *anyopaque, request: *Request) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        if (request.discovered) |discovered| {
            const root = discovered.root;
            if (self.model.repositoryForRoot(root) != null) return;
            const arena = request.arena.allocator();
            if (self.workspace.hasWorkspaceData()) {
                const policy = self.commands.configuration.getString("git.openRepositoryInParentFolders") orelse "prompt";
                if (std.mem.eql(u8, policy, "never")) {
                    const canonical_root = try trust.canonicalPath(self.options.io, arena, root);
                    if (!try self.trust.isInsideWorkspace(arena, canonical_root)) return;
                }
            }
            const folder = try trust.canonicalPath(self.options.io, arena, discovered.trust_folder);
            if (try self.trust.isTrustedPath(arena, folder)) return self.openTrusted(root);

            // Several worktrees or submodules can share one trust request.
            if (self.prompts.get(folder)) |prompt| return prompt.addRoot(root);
            const a = self.model.allocator;
            const prompt = try a.create(Prompt);
            errdefer a.destroy(prompt);
            prompt.* = .{ .owner = self, .folder = undefined, .arena = .init(a) };
            errdefer prompt.arena.deinit();
            prompt.folder = try prompt.arena.allocator().dupe(u8, folder);
            try prompt.addRoot(root);
            try self.prompts.put(a, prompt.folder, prompt);
            errdefer _ = self.prompts.remove(prompt.folder);
            const message = "You are opening a repository from a location that is not trusted. Do you trust the authors of the files in the repository you are opening?";
            prompt.handle = try self.trust_requests.requestResourcesTrust(prompt.folder, message, .{ .context = prompt, .complete = Prompt.complete, .dispose = Prompt.dispose });
        } else if (request.init_branch != null) {
            self.commands.host.report_status(self.commands.host.context, "Git initialization failed");
        } else if (request.disabled_reason != null) {
            try publishTrusted(context, request);
        }
    }

    fn openTrusted(self: *GitExtension, root: []const u8) !void {
        try self.model.requestRepositoryOpen(root, self.optionsForOpen(.read_trusted_root), .{ .context = self, .publish = publishTrusted });
    }

    fn publishTrusted(context: *anyopaque, request: *Request) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        if (!self.enabled) return;
        if (request.result) |result| if (self.model.repositoryForRoot(result.root) != null) return;
        const provider = try self.model.publishRepositoryOpen(request, self.optionsForOpen(.read_trusted_root)) orelse return;
        errdefer self.model.closeRepository(provider);
        try self.provider.attachRepository(provider, self.options.window, self.options.host_service.?);
        errdefer self.provider.detachSingleRepository(provider);
        provider.base.refresh_fn = refresh;
        provider.base.accept_input_command = .{ .id = "git.commit", .title = "Commit" };
        provider.base.execute_command = executeCommand;
        provider.base.is_hidden = !self.workspace.hasWorkspaceData();
        const quick = provider.quickDiffProviders();
        try self.scm.registerProvider(provider.interface(), if (provider.base.is_hidden) &.{} else &quick);
        errdefer self.scm.unregisterProvider(provider.interface());
        if (self.scm.service_api.?.getRepository(provider.id)) |registered| try provider.attachInput(registered.input);
        provider.watch(self.file_service) catch |err| std.log.warn("Git repository watch failed: {s}", .{@errorName(err)});
    }

    // The native provider carries the SourceControl argument that VS Code
    // passes to the Git command. The active repository can change independently.
    fn executeCommand(context: *anyopaque, command: scm_common.Command) !void {
        const provider: *Repository = @ptrCast(@alignCast(context));
        const self: *GitExtension = @ptrCast(@alignCast(provider.host.context));
        try self.commands.executeProviderCommand(provider, command);
    }

    fn refresh(context: *anyopaque) void {
        const provider: *Repository = @ptrCast(@alignCast(context));
        provider.refresh() catch {};
        _ = provider.refreshHistoryRefs(true);
    }

    fn close(context: *anyopaque, provider: *Repository) void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        self.provider.detachSingleRepository(provider);
        provider.detachInput();
        self.scm.unregisterProvider(provider.interface());
        self.model.closeRepository(provider);
    }
};
