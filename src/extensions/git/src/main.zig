// Port of vscode/extensions/git/src/main.ts. The compiled extension uses
// window services directly, without a second extension-host SCM provider.
const std = @import("std");
const api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const workspace = @import("../../../vs/workbench/services/workspaces/common/workspaceContextService.zig");
const trust = @import("../../../vs/workbench/services/workspaces/common/workspaceTrust.zig");
const TrustHandler = @import("../../../vs/workbench/contrib/workspace/browser/workspace.contribution.zig").WorkspaceTrustRequestHandler;
const dialogs = @import("../../../vs/platform/dialogs/common/dialogs.zig");
const files = @import("../../../vs/platform/files/common/files.zig");
const editor = @import("../../../vs/workbench/services/editor/common/editorService.zig");
const config = @import("../../../vs/platform/configuration/common/configuration.zig");
const Model = @import("model.zig").Model;
const Request = @import("model.zig").RepositoryOpenRequest;
const repository = @import("repository.zig");
const Repository = repository.Repository;
const FileSystem = @import("fileSystemProvider.zig").GitFileSystemProvider;

pub const GitExtension = struct {
    model: *Model,
    commands: *@import("commands.zig").CommandContribution,
    provider: *FileSystem,
    workspace: *workspace.WorkspaceContextService,
    editors: editor.IEditorService,
    file_service: files.IFileService,
    open_documents: FileSystem.OpenDocuments,
    options: Model.OpenOptions,
    scm: *@import("../../../vs/workbench/contrib/scm/browser/scm.contribution.zig").SCMContribution,
    prompts: std.StringHashMapUnmanaged(*Prompt) = .empty,
    enabled: bool = false,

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
        root: []const u8,
        handle: ?dialogs.IDialogHandle = null,
        fn complete(context: *anyopaque, choice: ?usize) void {
            const self: *Prompt = @ptrCast(@alignCast(context));
            if (choice != 0 or !self.owner.enabled) return;
            self.owner.model.requestRepositoryOpen(self.root, self.owner.optionsForOpen(.read_trusted_root), .{ .context = self.owner, .publish = publishTrusted }) catch {};
        }
        fn dispose(context: *anyopaque) void {
            const self: *Prompt = @ptrCast(@alignCast(context));
            const a = self.owner.model.allocator;
            _ = self.owner.prompts.remove(self.root);
            self.arena.deinit();
            a.destroy(self);
        }
    };

    fn publish(context: *anyopaque, request: *Request) !void {
        const self: *GitExtension = @ptrCast(@alignCast(context));
        if (request.discovered_root) |root| {
            const a = self.model.allocator;
            const service = trust.WorkspaceTrustManagementService{ .io = self.options.io, .workspace = self.workspace };
            if (!try service.getUriTrustInfo(a, .{ .scheme = "file", .path = .{ .raw = root } })) {
                if (self.model.repositoryForRoot(root) != null or self.prompts.contains(root)) return;
                if (self.workspace.hasWorkspaceData()) {
                    const policy = self.commands.configuration.getString("git.openRepositoryInParentFolders") orelse "prompt";
                    if (std.mem.eql(u8, policy, "never")) return;
                }
                const prompt = try a.create(Prompt);
                errdefer a.destroy(prompt);
                prompt.* = .{ .owner = self, .root = undefined, .arena = .init(a) };
                errdefer prompt.arena.deinit();
                prompt.root = try prompt.arena.allocator().dupe(u8, root);
                try self.prompts.put(a, prompt.root, prompt);
                errdefer _ = self.prompts.remove(prompt.root);
                const handler = TrustHandler{ .dialog = self.commands.dialogs.* };
                prompt.handle = try handler.prompt(prompt.arena.allocator(), prompt.root, null, .{ .context = prompt, .complete = Prompt.complete, .dispose = Prompt.dispose });
                return;
            }
            try self.model.requestRepositoryOpen(root, self.optionsForOpen(.read_trusted_root), .{ .context = self, .publish = publishTrusted });
        } else if (request.init_branch != null) {
            self.commands.host.report_status(self.commands.host.context, "Git initialization failed");
        } else if (request.disabled_reason != null) {
            try publishTrusted(context, request);
        }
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
        provider.base.is_hidden = !self.workspace.hasWorkspaceData();
        const quick = provider.quickDiffProviders();
        try self.scm.registerProvider(provider.interface(), if (provider.base.is_hidden) &.{} else &quick);
        errdefer self.scm.unregisterProvider(provider.interface());
        if (self.scm.service_api.?.getRepository(provider.id)) |registered| try provider.attachInput(registered.input);
        provider.watch(self.file_service) catch |err| std.log.warn("Git repository watch failed: {s}", .{@errorName(err)});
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
