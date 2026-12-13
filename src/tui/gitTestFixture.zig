// In-process SCM fixture for terminal tests and diff benchmarks. The app
// receives Git registrations exclusively from the extension host.
const TerminalWorkbench = @import("workbenchWindow.zig").TerminalWorkbench;
const repository_mod = @import("../extensions/git/src/repository.zig");

comptime {
    if (!@import("builtin").is_test) @compileError("Git fixture requires a test build");
}

pub fn init(wb: *TerminalWorkbench) !void {
    try bind(wb);
    for (wb.workspace.getWorkspace().folders.items) |folder| try openGitRepository(wb, folder.resource);
    // Deliver SCMViewService's batched registration event before the first render.
    const views = wb.scm.view_service orelse return;
    const time = @import("../vs/base/common/timeCompat.zig");
    const deadline = time.milliTimestamp(wb.io) + 5000;
    while (views.visibility_task.at != null) {
        const now = time.milliTimestamp(wb.io);
        if (now >= deadline) return error.TestExpectedRepositoryRegistration;
        _ = try wb.window_events.dispatchChecked(now);
    }
}

pub fn initAsync(wb: *TerminalWorkbench) !void {
    try bind(wb);
    for (wb.workspace.getWorkspace().folders.items) |folder| try scanGitRepository(wb, folder.resource);
}

fn bind(wb: *TerminalWorkbench) !void {
    try wb.registerGitFileSystem();
    try wb.git_model.bindWorkspace(wb.workspace, wb.editor_api, .{ .context = wb, .open_repository = scanGitRepository, .close_repository = closeGitRepository });
}

pub fn enableUriDiscovery(wb: *TerminalWorkbench) !void {
    try wb.registerGitFileSystem();
    wb.git_file_provider.setRepositoryDiscovery(.{ .context = wb, .open = discoverGitResourceRepository, .capture = captureGitResourceRepository, .publish = publishGitResourceRepository });
}

fn discoverGitResourceRepository(context: *anyopaque, path: []const u8) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    // The Git filesystem provider implicitly opens repositories only when
    // there are no workspace folders (the native equivalent of an empty
    // editor window). Normal workspaces use their discovered repositories.
    if (self.workspaceFolderPath() != null) return;
    try openGitRepository(self, path);
}

fn captureGitResourceRepository(context: *anyopaque, path: []const u8) !?*@import("../extensions/git/src/model.zig").RepositoryOpenRequest {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (self.workspaceFolderPath() != null) return null;
    return self.git_model.captureRepositoryOpen(path, gitOpenOptions(self));
}

fn publishGitResourceRepository(context: *anyopaque, request: *@import("../extensions/git/src/model.zig").RepositoryOpenRequest) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (try self.git_model.publishRepositoryOpen(request, gitOpenOptions(self))) |provider| try registerOpenedGitRepository(self, provider);
}

fn scanGitRepository(context: *anyopaque, root: []const u8) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    try self.git_model.requestRepositoryOpen(root, gitOpenOptions(self), .{ .context = self, .publish = publishGitResourceRepository });
}

fn closeGitRepository(context: *anyopaque, provider: *repository_mod.Repository) void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    self.git_file_provider.detachSingleRepository(provider);
    self.scm.unregisterProvider(provider.interface());
    self.git_model.closeRepository(provider);
}

fn gitOpenOptions(self: *TerminalWorkbench) @import("../extensions/git/src/model.zig").Model.OpenOptions {
    return .{
        .io = self.io,
        .configuration = self.configuration,
        .context_keys = if (self.context_keys) |keys| keys.interface() else null,
        .window = &self.window_events,
        .host_service = self.host_api,
        .host = .{ .context = self, .open_change = providerOpenChange },
        .on_disabled = gitDisabled,
        .on_disabled_context = self,
        .scan_repository = scanGitRepository,
        .notifications = self.notification_api,
    };
}

fn openGitRepository(self: *TerminalWorkbench, root: []const u8) !void {
    const provider = (try self.git_model.openRepository(root, gitOpenOptions(self))) orelse return;
    try registerOpenedGitRepository(self, provider);
}

fn registerOpenedGitRepository(self: *TerminalWorkbench, provider: *repository_mod.Repository) !void {
    const scm_api = try self.scm.ensureService();
    if (scm_api.getRepository(provider.id) != null) return;
    const first = self.scm.changes == null;
    errdefer {
        if (first) self.scm.detachProvider();
        self.git_file_provider.detachSingleRepository(provider);
        self.git_model.closeRepository(provider);
    }
    try self.git_file_provider.attachRepository(provider, &self.window_events, self.host_api);
    if (first) try self.initSCM();
    provider.base.refresh_fn = refresh;
    const quick = provider.quickDiffProviders();
    try self.scm.registerProvider(provider.interface(), &quick);
    provider.watch(self.file_service_api) catch {};
    self.requestFrame();
}

fn refresh(context: *anyopaque) void {
    const repository: *repository_mod.Repository = @ptrCast(@alignCast(context));
    repository.refresh() catch {};
    _ = repository.refreshHistoryRefs(true);
}

fn gitDisabled(context: ?*anyopaque, reason: []const u8) void {
    const raw_context = context orelse return;
    const self: *TerminalWorkbench = @ptrCast(@alignCast(raw_context));
    self.setStatusHint("Source Control disabled: {s}", .{reason});
}

fn providerOpenChange(context: *anyopaque, provider: *repository_mod.Repository, resource: *repository_mod.GitScmResource) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return self.git_commands.commandsFor(provider).openChange(resource);
}
