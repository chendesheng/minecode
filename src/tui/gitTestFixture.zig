// Exercise production Git activation. Only explicit virtual URI tests use a custom discovery hook.
const TerminalWorkbench = @import("../vs/workbench/electron-browser/terminalWorkbench.zig").TerminalWorkbench;
const repository_mod = @import("../extensions/git/src/repository.zig");

comptime {
    if (!@import("builtin").is_test) @compileError("Git fixture requires a test build");
}

pub fn init(wb: *TerminalWorkbench) !void {
    try initAsync(wb);
    // Deliver SCMViewService's batched registration event before the first render.
    const views = wb.scm.view_service orelse return;
    const time = @import("../vs/base/common/timeCompat.zig");
    const deadline = time.milliTimestamp(wb.io) + 5000;
    while (wb.git_extension.model.workspace_scans.items.len != 0 or wb.git_extension.model.pending_repository_openings.items.len != 0 or views.visibility_task.at != null) {
        const now = time.milliTimestamp(wb.io);
        if (now >= deadline) return error.TestExpectedRepositoryRegistration;
        _ = try wb.window_events.dispatchChecked(now);
        try @import("std").Io.sleep(wb.async_io, .fromMilliseconds(1), .awake);
    }
}

pub fn initAsync(wb: *TerminalWorkbench) !void {
    if (wb.scm.changes == null) try wb.initSCM();
    try wb.git_extension.register(wb.instantiation, null);
}

pub fn enableUriDiscovery(wb: *TerminalWorkbench) !void {
    try wb.git_extension.model.watchActiveRepository(wb.scm.view_service_api.?);
    try wb.git_extension.provider.register(wb.file_service_api, wb.git_extension.open_documents);
    wb.git_extension.provider.setRepositoryDiscovery(.{ .context = wb, .open = discoverGitResourceRepository, .capture = captureGitResourceRepository, .publish = publishGitResourceRepository });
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
    return self.git_extension.model.captureRepositoryOpen(path, gitOpenOptions(self));
}

fn publishGitResourceRepository(context: *anyopaque, request: *@import("../extensions/git/src/model.zig").RepositoryOpenRequest) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (try self.git_extension.model.publishRepositoryOpen(request, gitOpenOptions(self))) |provider| try registerOpenedGitRepository(self, provider);
}

fn scanGitRepository(context: *anyopaque, root: []const u8) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    try self.git_extension.model.requestRepositoryOpen(root, gitOpenOptions(self), .{ .context = self, .publish = publishGitResourceRepository });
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
    const provider = (try self.git_extension.model.openRepository(root, gitOpenOptions(self))) orelse return;
    try registerOpenedGitRepository(self, provider);
}

fn registerOpenedGitRepository(self: *TerminalWorkbench, provider: *repository_mod.Repository) !void {
    const scm_api = try self.scm.ensureService();
    if (scm_api.getRepository(provider.id) != null) return;
    const first = self.scm.changes == null;
    errdefer {
        if (first) self.scm.detachProvider();
        self.git_extension.provider.detachSingleRepository(provider);
        self.git_extension.model.closeRepository(provider);
    }
    try self.git_extension.provider.attachRepository(provider, &self.window_events, self.host_api);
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
    return self.git_extension.commands.commandsFor(provider).openChange(resource);
}
