// Port of `src/vs/workbench/contrib/files/browser/workspaceWatcher.ts`.
//
// Terminal adaptation: there is no `INotificationService`/opener/telemetry, so
// watcher errors are classified with the upstream ENOSPC/EUNKNOWN/ETERM
// strings and reported through the workbench logger/status callback. The
// watch requests themselves are the upstream ones: one recursive request per
// workspace folder plus `files.watcherInclude` paths, with the enabled
// `files.watcherExclude` patterns attached.

const std = @import("std");
const Allocator = std.mem.Allocator;
const files = @import("../../../../platform/files/common/files.zig");
const configuration_mod = @import("../../../../platform/configuration/common/configuration.zig");
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;

const WatchedFolder = struct {
    handles: std.ArrayList(files.FileWatch),

    fn deinit(self: *WatchedFolder, allocator: Allocator) void {
        for (self.handles.items) |handle| handle.dispose();
        self.handles.deinit(allocator);
    }
};

pub const WorkspaceWatcher = struct {
    pub const ID = "workbench.contrib.workspaceWatcher";
    pub const Dependencies = struct { allocator: Allocator, report: ReportFn };
    pub fn createContribution(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, args: *Dependencies) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const watcher = try init(args.allocator, (try accessor.get(configuration_mod.configuration_service_id)).*, try accessor.get(@import("../../../services/workspaces/common/workspaceContextService.zig").workspace_context_service_id), (try accessor.get(files.file_service_id)).*, args.report);
        return .from(WorkspaceWatcher, watcher, deinit);
    }
    allocator: Allocator,
    configuration: configuration_mod.IConfigurationService,
    workspace: *WorkspaceContextService,
    file_service: files.IFileService,
    watched: std.StringHashMap(WatchedFolder),
    folder_listener: ?usize = null,
    config_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    error_listener: ?@import("../../../../base/common/event.zig").Emitter([]const u8).ListenerId = null,
    report: ReportFn,
    report_context: *anyopaque,

    pub const ReportFn = struct {
        context: *anyopaque,
        callback: *const fn (context: *anyopaque, message: []const u8) void,
    };

    pub fn init(
        allocator: Allocator,
        configuration: configuration_mod.IConfigurationService,
        workspace: *WorkspaceContextService,
        file_service: files.IFileService,
        report: ReportFn,
    ) !*WorkspaceWatcher {
        const self = try allocator.create(WorkspaceWatcher);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .configuration = configuration,
            .workspace = workspace,
            .file_service = file_service,
            .watched = std.StringHashMap(WatchedFolder).init(allocator),
            .config_listener = null,
            .error_listener = null,
            .report = report,
            .report_context = report.context,
        };
        errdefer {
            if (self.config_listener) |listener| listener.dispose();
            if (self.error_listener) |listener| self.file_service.on_did_watch_error.unlisten(listener);
            if (self.folder_listener) |id| workspace.on_did_change_workspace_folders.unlisten(id);
            self.unwatchAll();
            self.watched.deinit();
        }

        self.folder_listener = try workspace.on_did_change_workspace_folders.listen(self, onFoldersChanged);
        if (configuration.on_did_change_configuration) |changes| self.config_listener = try changes.listenDisposable(self, onConfigurationChanged);
        self.error_listener = try file_service.on_did_watch_error.listen(self, onWatchError);
        try self.refresh();
        return self;
    }

    pub fn deinit(self: *WorkspaceWatcher) void {
        if (self.folder_listener) |id| self.workspace.on_did_change_workspace_folders.unlisten(id);
        if (self.config_listener) |listener| {
            listener.dispose();
            self.config_listener = null;
        }
        if (self.error_listener) |listener| {
            self.file_service.on_did_watch_error.unlisten(listener);
            self.error_listener = null;
        }
        self.unwatchAll();
        self.watched.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    /// Upstream `refresh`: unwatch everything, then watch every workspace
    /// folder with the current configuration.
    pub fn refresh(self: *WorkspaceWatcher) !void {
        self.unwatchAll();
        const folders = self.workspace.getWorkspace().folders.items;
        for (folders) |*folder| {
            if (!std.fs.path.isAbsolute(folder.resource)) continue;
            self.watchWorkspace(folder) catch |err| {
                const text = std.fmt.allocPrint(
                    self.allocator,
                    "failed to watch workspace folder {s}: {s}",
                    .{ folder.resource, @errorName(err) },
                ) catch continue;
                defer self.allocator.free(text);
                self.reportMessage(text);
            };
        }
    }

    fn watchWorkspace(self: *WorkspaceWatcher, folder: *const @import("../../../../platform/workspace/common/workspace.zig").WorkspaceFolder) !void {
        if (!std.fs.path.isAbsolute(folder.resource) or self.watched.contains(folder.resource)) return;
        var excludes: std.ArrayList([]const u8) = .empty;
        defer {
            for (excludes.items) |value| self.allocator.free(value);
            excludes.deinit(self.allocator);
        }
        try self.collectExcludes(folder.resource, &excludes);

        var paths: std.ArrayList([]u8) = .empty;
        defer {
            for (paths.items) |path| self.allocator.free(path);
            paths.deinit(self.allocator);
        }
        try self.collectPaths(folder, &paths);

        var handles: std.ArrayList(files.FileWatch) = .empty;
        errdefer {
            for (handles.items) |handle| handle.dispose();
            handles.deinit(self.allocator);
        }
        for (paths.items) |path| {
            const handle = try self.file_service.watch(.{ .scheme = "file", .path = .{ .raw = path } }, .{
                .recursive = true,
                .excludes = excludes.items,
            });
            errdefer handle.dispose();
            try handles.append(self.allocator, handle);
        }

        const key = try self.allocator.dupe(u8, folder.resource);
        errdefer self.allocator.free(key);
        try self.watched.put(key, .{ .handles = handles });
    }

    fn collectExcludes(self: *WorkspaceWatcher, folder: []const u8, out: *std.ArrayList([]const u8)) !void {
        const value = self.configuration.getValueWithOverrides("files.watcherExclude", .{ .resource = folder }) orelse return;
        if (value.* != .object) return;
        var iterator = value.object.iterator();
        while (iterator.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, "__proto__")) continue;
            const enabled = switch (entry.value_ptr.*) {
                .bool => |enabled| enabled,
                else => false,
            };
            if (!enabled) continue;
            const pattern = try self.allocator.dupe(u8, entry.key_ptr.*);
            out.append(self.allocator, pattern) catch |err| {
                self.allocator.free(pattern);
                return err;
            };
        }
    }

    fn collectPaths(
        self: *WorkspaceWatcher,
        folder: *const @import("../../../../platform/workspace/common/workspace.zig").WorkspaceFolder,
        out: *std.ArrayList([]u8),
    ) !void {
        try out.ensureUnusedCapacity(self.allocator, 1);
        const root = try std.fs.path.resolve(self.allocator, &.{folder.resource});
        out.appendAssumeCapacity(root);
        const ignore_case = @import("builtin").os.tag != .linux;

        const value = self.configuration.getValueWithOverrides("files.watcherInclude", .{ .resource = folder.resource }) orelse return;
        if (value.* != .array) return;
        for (value.array.items) |item| {
            const include = switch (item) {
                .string => |text| text,
                else => continue,
            };
            if (include.len == 0) continue;

            const candidate = if (std.fs.path.isAbsolute(include))
                std.fs.path.resolve(self.allocator, &.{include}) catch |err| return err
            else
                std.fs.path.resolve(self.allocator, &.{ folder.resource, include }) catch |err| return err;

            if (std.fs.path.isAbsolute(include) and
                !files.pathEqual(candidate, root, ignore_case) and
                !files.isParent(candidate, root, ignore_case))
            {
                self.allocator.free(candidate);
                continue;
            }
            for (out.items) |existing| {
                if (files.pathEqual(candidate, existing, ignore_case)) break;
            } else {
                out.append(self.allocator, candidate) catch |err| {
                    self.allocator.free(candidate);
                    return err;
                };
                continue;
            }
            self.allocator.free(candidate);
        }
    }

    fn unwatchAll(self: *WorkspaceWatcher) void {
        while (self.watched.count() != 0) {
            var keys = self.watched.keyIterator();
            self.unwatchWorkspace(keys.next().?.*);
        }
    }

    fn unwatchWorkspace(self: *WorkspaceWatcher, path: []const u8) void {
        const removed = self.watched.fetchRemove(path) orelse return;
        var value = removed.value;
        value.deinit(self.allocator);
        self.allocator.free(removed.key);
    }

    fn onFoldersChanged(change: @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceFoldersChangeEvent, self: *WorkspaceWatcher) !void {
        for (change.removed) |folder| self.unwatchWorkspace(folder.resource);
        for (change.added) |*folder| try self.watchWorkspace(folder);
    }

    fn onConfigurationChanged(change: configuration_mod.Change, self: *WorkspaceWatcher) !void {
        if (change.keys.len == 0 or configuration_mod.affectsConfiguration(change, "files.watcherExclude") or
            configuration_mod.affectsConfiguration(change, "files.watcherInclude"))
        {
            try self.refresh();
        }
    }

    fn onWatchError(message: []const u8, self: *WorkspaceWatcher) !void {
        if (std.mem.indexOf(u8, message, "ENOSPC") != null) {
            self.reportMessage("Unable to watch for file changes. Please exclude large folders with files.watcherExclude.");
        } else if (std.mem.indexOf(u8, message, "EUNKNOWN") != null) {
            self.reportMessage("File changes watcher stopped unexpectedly. A reload may enable the watcher again unless the workspace cannot be watched for file changes.");
        } else if (std.mem.indexOf(u8, message, "ETERM") != null) {
            self.reportMessage("File watcher terminated unexpectedly.");
        } else {
            self.reportMessage(message);
        }
    }

    fn reportMessage(self: *WorkspaceWatcher, message: []const u8) void {
        self.report.callback(self.report.context, message);
    }
};

test "workspace watcher reports registered provider failures and detaches on disposal" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const workspace = try WorkspaceContextService.initWithFolders(a, "test", &.{});
    defer workspace.deinit();
    const config = try ConfigurationService.init(a, io, workspace, .{});
    defer config.deinit();
    var disk = @import("../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider.init(a, io);
    defer disk.deinit();
    var service = @import("../../../../platform/files/common/fileService.zig").ProviderFileService.init(a);
    defer service.deinit();
    const registration = try service.registerProvider("file", disk.interface());
    defer registration.dispose();
    const Sink = struct {
        last: []const u8 = "",
        fn report(ctx: *anyopaque, message: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = message;
        }
    };
    var sink = Sink{};
    const watcher = try WorkspaceWatcher.init(a, config.interface(), workspace, service.interface(), .{ .context = &sink, .callback = Sink.report });
    {
        defer watcher.deinit();
        try disk.on_did_watch_error.fire("Inotify limit reached (ENOSPC)");
        try std.testing.expect(std.mem.indexOf(u8, sink.last, "files.watcherExclude") != null);
        try disk.on_did_watch_error.fire("read failed (EUNKNOWN)");
        try std.testing.expect(std.mem.indexOf(u8, sink.last, "reload") != null);
        try disk.on_did_watch_error.fire("worker failed (ETERM)");
        try std.testing.expectEqualStrings("File watcher terminated unexpectedly.", sink.last);
    }
    sink.last = "";
    try disk.on_did_watch_error.fire("worker failed (ETERM)");
    try std.testing.expectEqualStrings("", sink.last);
}
