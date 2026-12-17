// Exercise production Git activation. Only explicit virtual URI tests use a custom discovery hook.
const std = @import("std");
const time_compat = @import("../vs/base/common/timeCompat.zig");
const TerminalWorkbench = @import("../vs/workbench/electron-browser/terminalWorkbench.zig").TerminalWorkbench;
pub const uri = @import("../extensions/git/src/uri.zig");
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
    while (wb.workspace_extensions.git.model.workspace_scans.items.len != 0 or wb.workspace_extensions.git.model.pending_repository_openings.items.len != 0 or views.visibility_task.at != null) {
        const now = time.milliTimestamp(wb.io);
        if (now >= deadline) return error.TestExpectedRepositoryRegistration;
        _ = try wb.window_events.dispatchChecked(now);
        try @import("std").Io.sleep(wb.async_io, .fromMilliseconds(1), .awake);
    }
}

pub fn initAsync(wb: *TerminalWorkbench) !void {
    try wb.workspace_extensions.activate(wb.instantiation, wb.builtin_host, null);
}

pub fn enableUriDiscovery(wb: *TerminalWorkbench) !void {
    try wb.workspace_extensions.git.model.watchActiveRepository(wb.scm.view_service_api.?);
    try wb.workspace_extensions.git.provider.register(wb.file_service_api, wb.workspace_extensions.git.open_documents);
    wb.workspace_extensions.git.provider.setRepositoryDiscovery(.{ .context = wb, .open = discoverGitResourceRepository, .capture = captureGitResourceRepository, .publish = publishGitResourceRepository });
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
    return self.workspace_extensions.git.model.captureRepositoryOpen(path, gitOpenOptions(self));
}

fn publishGitResourceRepository(context: *anyopaque, request: *@import("../extensions/git/src/model.zig").RepositoryOpenRequest) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    if (try self.workspace_extensions.git.model.publishRepositoryOpen(request, gitOpenOptions(self))) |provider| try registerOpenedGitRepository(self, provider);
}

fn scanGitRepository(context: *anyopaque, root: []const u8) !void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    try self.workspace_extensions.git.model.requestRepositoryOpen(root, gitOpenOptions(self), .{ .context = self, .publish = publishGitResourceRepository });
}

fn gitOpenOptions(self: *TerminalWorkbench) @import("../extensions/git/src/model.zig").Model.OpenOptions {
    return .{
        .io = self.io,
        .configuration = self.configuration,
        .context_keys = self.context_keys.interface(),
        .window = &self.window_events,
        .host_service = self.host_api,
        .host = .{ .context = self, .open_resource = providerOpenResource },
        .on_disabled = gitDisabled,
        .on_disabled_context = self,
        .scan_repository = scanGitRepository,
        .notifications = self.notification_api,
    };
}

fn openGitRepository(self: *TerminalWorkbench, root: []const u8) !void {
    const provider = (try self.workspace_extensions.git.model.openRepository(root, gitOpenOptions(self))) orelse return;
    try registerOpenedGitRepository(self, provider);
}

fn registerOpenedGitRepository(self: *TerminalWorkbench, provider: *repository_mod.Repository) !void {
    const scm_api = try self.scm.ensureService();
    if (scm_api.getRepository(provider.id) != null) return;
    errdefer {
        self.workspace_extensions.git.provider.detachSingleRepository(provider);
        self.workspace_extensions.git.model.closeRepository(provider);
    }
    try self.workspace_extensions.git.provider.attachRepository(provider, &self.window_events, self.host_api);
    try provider.registerSourceControl(scm_api.*, self.scm.quick_diff_api.?.*);
    provider.watch(self.file_service_api) catch {};
    self.requestFrame();
}

fn gitDisabled(context: ?*anyopaque, reason: []const u8) void {
    const raw_context = context orelse return;
    const self: *TerminalWorkbench = @ptrCast(@alignCast(raw_context));
    self.statusbar.setStatusHint("Source Control disabled: {s}", .{reason});
}

fn providerOpenResource(context: *anyopaque, _: *repository_mod.Repository, resource: *repository_mod.GitScmResource) anyerror!void {
    const self: *TerminalWorkbench = @ptrCast(@alignCast(context));
    return self.workspace_extensions.git.commands.openResource(resource);
}

pub fn runGitTest(allocator: std.mem.Allocator, root: []const u8, args: []const []const u8) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    try argv.append(allocator, "-C");
    try argv.append(allocator, root);
    try argv.appendSlice(allocator, args);
    const result = std.process.run(allocator, std.testing.io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(20_000), .clock = .awake } },
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

pub fn pumpDiffForTests(workbench: *TerminalWorkbench) !void {
    var guard: usize = 0;
    while (workbench.editor_opening.isResolvingDiff() and guard < 5000) : (guard += 1) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (workbench.editor_opening.isResolvingDiff()) std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(!workbench.editor_opening.isResolvingDiff());
}

// Pump the real window completion queue rather than assuming that the Git
// provider's history result is available synchronously after refresh or click.
pub fn pumpHistoryForTests(workbench: *TerminalWorkbench) !void {
    const view = workbench.scm.history orelse return error.TestExpectedHistoryView;
    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (view.page_job != null and time_compat.milliTimestamp(std.testing.io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (view.page_job != null) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(view.page_job == null);
}

/// Pumps the window queue until the Git operation FIFO is empty. Git work runs
/// on a WorkerIo backing worker, so completions arrive through window events.
pub fn pumpGitOperations(workbench: *TerminalWorkbench) !void {
    const deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
    while (true) {
        const repository = workbench.workspace_extensions.git.model.repository orelse break;
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        if (!repository.hasPendingOperations()) break;
        if (time_compat.milliTimestamp(std.testing.io) >= deadline) return error.TestExpectedOperationCompletion;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

pub fn captureGitTest(allocator: std.mem.Allocator, root: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    try argv.append(allocator, "-C");
    try argv.append(allocator, root);
    try argv.appendSlice(allocator, args);
    const result = std.process.run(allocator, std.testing.io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(20_000), .clock = .awake } },
    }) catch return null;
    defer allocator.free(result.stderr);
    if (!(result.term == .exited and result.term.exited == 0)) {
        allocator.free(result.stdout);
        return null;
    }
    return result.stdout;
}
