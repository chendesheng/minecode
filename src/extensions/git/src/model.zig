// Port of `vscode/extensions/git/src/model.ts`. Repository opens use cancellable window workers.
// The compiled extension observes SCMViewService's selected repository
// directly. The service owns editor/focus ordering and pinning policy.
const std = @import("std");
const scm = @import("../../../vs/workbench/contrib/scm/common/scm.zig");
const Allocator = std.mem.Allocator;
const files = @import("../../../vs/platform/files/common/files.zig");
const extpath = @import("../../../vs/base/common/extpath.zig");
const git_util = @import("util.zig");
const Git = @import("git.zig").Git;
const git = @import("git.zig");
const repository_mod = @import("repository.zig");
const Repository = repository_mod.Repository;
const ConfigurationService = @import("../../../vs/workbench/services/configuration/browser/configurationService.zig").ConfigurationService;
const dispatch = @import("../../../vs/base/common/windowDispatch.zig");
const WindowQueue = dispatch.Queue;
const time = @import("../../../vs/base/common/timeCompat.zig");
const INotificationService = @import("../../../vs/platform/notification/common/notification.zig").INotificationService;
const Emitter = @import("../../../vs/base/common/event.zig").Emitter;
const workspace_context = @import("../../../vs/workbench/services/workspaces/common/workspaceContextService.zig");
const editor_service = @import("../../../vs/workbench/services/editor/common/editorService.zig");

const SnapshotSource = @import("../../../vs/editor/browser/widget/diffEditor/diffProviderFactoryService.zig").SnapshotSource;

/// Immutable Git virtual-document request. All data is copied before
/// scheduling; the worker creates its own Git reader and never accesses the
/// repository model, status cache or extension callbacks.
const SnapshotRead = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    exe: []const u8,
    timeout: std.Io.Timeout,
    max_file_size: usize,
    root: []const u8,
    path: []const u8,
    original_path: []const u8,
    modified_path: []const u8,
    source: union(enum) {
        refs: struct { working: ?[]const u8, left: git.DiffRef, right: git.DiffRef, has_diff: bool },
        revisions: struct { left: ?[]const u8, right: []const u8 },
    },

    fn destroy(context: *anyopaque) void {
        const self: *SnapshotRead = @ptrCast(@alignCast(context));
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn resource(self: *SnapshotRead, allocator: Allocator, relative: []const u8, ref: []const u8, working_file: bool) !SnapshotSource.Resource {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        return .{
            .path = path,
            .uri = if (working_file) .{ .scheme = "file", .host = .{ .raw = "" }, .path = .{ .raw = path } } else try @import("uri.zig").toGitUri(allocator, path, ref),
            .is_working_file = working_file,
        };
    }

    const Encoding = @import("../../../vs/workbench/services/textfile/common/encoding.zig");

    const Side = struct {
        resource: SnapshotSource.Resource,
        text: []const u8 = "",
        available: bool = false,
    };

    /// Decode Git and disk buffers through the same codec used by the file
    /// service. The immutable snapshot is never published as a fake aligned
    /// document; the real URI models own the resulting individual texts.
    fn readSide(self: *SnapshotRead, reader: *Git, a: Allocator, relative: []const u8, uri_ref: []const u8, read_ref: ?[]const u8, working: bool, open_text: ?[]const u8) !Side {
        if (working) if (open_text) |text| {
            return .{ .resource = try self.resource(a, relative, uri_ref, true), .text = text, .available = true };
        };
        var side: Side = .{ .resource = try self.resource(a, relative, uri_ref, false) };
        if (read_ref == null and !working) return side; // absent side
        // Keep the upstream ~1/~2/~3 URI identities; only the Git CLI
        // boundary converts them to the index-stage syntax.
        const stage = if (read_ref) |revision| @import("uri.zig").normalizeIndexStage(revision) else null;
        const bytes = (if (working)
            reader.readWorkingBuffer(self.root, relative)
        else
            reader.readGitBuffer(self.root, if (stage) |ref| &ref else read_ref.?, relative)) catch |err| {
            if (err == error.OutOfMemory) return err;
            side.resource.failure = err;
            return side;
        };
        const decoded = (try Encoding.decodeTextOwned(a, bytes)) orelse return side;
        if (working) side.resource = try self.resource(a, relative, uri_ref, true);
        side.resource.encoding = @tagName(decoded.encoding);
        side.text = decoded.text;
        side.available = true;
        return side;
    }

    const LockedAllocator = struct {
        child: Allocator,
        io: std.Io,
        mutex: std.Io.Mutex = .init,

        fn allocator(self: *LockedAllocator) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    fn readRefConcurrent(self: *SnapshotRead, a: Allocator, relative: []const u8, ref: git.DiffRef, working: ?[]const u8, left: bool) !Side {
        const reader = try Git.init(a, .{ .git_path = self.exe, .io = self.io });
        defer reader.deinit();
        reader.timeout = self.timeout;
        reader.max_file_size = self.max_file_size;
        return self.readRef(reader, a, relative, ref, working, left);
    }

    fn readRevisionConcurrent(self: *SnapshotRead, a: Allocator, relative: []const u8, revision: []const u8) !Side {
        const reader = try Git.init(a, .{ .git_path = self.exe, .io = self.io });
        defer reader.deinit();
        reader.timeout = self.timeout;
        reader.max_file_size = self.max_file_size;
        return self.readSide(reader, a, relative, revision, revision, false, null);
    }

    fn readRef(self: *SnapshotRead, reader: *Git, a: Allocator, relative: []const u8, ref: git.DiffRef, working: ?[]const u8, left: bool) !Side {
        return switch (ref) {
            .head => self.readSide(reader, a, relative, "HEAD", "HEAD", false, null),
            .index => self.readSide(reader, a, relative, if (left) "~" else "", "", false, null),
            .working => self.readSide(reader, a, relative, "wt", null, true, working),
            .empty => blk: {
                const empty = try reader.getEmptyTree(self.root);
                break :blk self.readSide(reader, a, relative, empty, null, false, null);
            },
        };
    }

    fn read(context: *anyopaque, allocator: Allocator) !SnapshotSource.Texts {
        const self: *SnapshotRead = @ptrCast(@alignCast(context));
        var locked = LockedAllocator{ .child = allocator, .io = self.io };
        var original: Side = undefined;
        var modified: Side = undefined;
        switch (self.source) {
            .refs => |refs| {
                const left_needs_io = refs.left != .empty and !(refs.left == .working and refs.working != null);
                const right_needs_io = refs.right != .empty and !(refs.right == .working and refs.working != null);
                if (left_needs_io and right_needs_io) {
                    const safe = locked.allocator();
                    if (self.io.concurrent(readRefConcurrent, .{ self, safe, self.modified_path, refs.right, refs.working, false })) |future| {
                        var right_future = future;
                        errdefer _ = right_future.cancel(self.io) catch {};
                        const reader = try Git.init(safe, .{ .git_path = self.exe, .io = self.io });
                        defer reader.deinit();
                        reader.timeout = self.timeout;
                        reader.max_file_size = self.max_file_size;
                        original = try self.readRef(reader, safe, self.original_path, refs.left, refs.working, true);
                        modified = try right_future.await(self.io);
                    } else |_| {
                        const reader = try Git.init(allocator, .{ .git_path = self.exe, .io = self.io });
                        defer reader.deinit();
                        reader.timeout = self.timeout;
                        reader.max_file_size = self.max_file_size;
                        original = try self.readRef(reader, allocator, self.original_path, refs.left, refs.working, true);
                        modified = try self.readRef(reader, allocator, self.modified_path, refs.right, refs.working, false);
                    }
                } else {
                    const reader = try Git.init(allocator, .{ .git_path = self.exe, .io = self.io });
                    defer reader.deinit();
                    reader.timeout = self.timeout;
                    reader.max_file_size = self.max_file_size;
                    original = try self.readRef(reader, allocator, self.original_path, refs.left, refs.working, true);
                    modified = try self.readRef(reader, allocator, self.modified_path, refs.right, refs.working, false);
                }
                if (!original.available and !modified.available and !refs.has_diff) {
                    if (std.Io.Dir.cwd().access(self.io, self.path, .{})) |_| {
                        return error.DiffUnavailable;
                    } else |_| {}
                }
            },
            .revisions => |refs| {
                if (refs.left) |left_rev| {
                    const safe = locked.allocator();
                    if (self.io.concurrent(readRevisionConcurrent, .{ self, safe, self.modified_path, refs.right })) |future| {
                        var right_future = future;
                        errdefer _ = right_future.cancel(self.io) catch {};
                        const reader = try Git.init(safe, .{ .git_path = self.exe, .io = self.io });
                        defer reader.deinit();
                        reader.timeout = self.timeout;
                        reader.max_file_size = self.max_file_size;
                        original = try self.readSide(reader, safe, self.original_path, left_rev, left_rev, false, null);
                        modified = try right_future.await(self.io);
                    } else |_| {
                        const reader = try Git.init(allocator, .{ .git_path = self.exe, .io = self.io });
                        defer reader.deinit();
                        reader.timeout = self.timeout;
                        reader.max_file_size = self.max_file_size;
                        original = try self.readSide(reader, allocator, self.original_path, left_rev, left_rev, false, null);
                        modified = try self.readSide(reader, allocator, self.modified_path, refs.right, refs.right, false, null);
                    }
                } else {
                    const reader = try Git.init(allocator, .{ .git_path = self.exe, .io = self.io });
                    defer reader.deinit();
                    reader.timeout = self.timeout;
                    reader.max_file_size = self.max_file_size;
                    const empty = try reader.getEmptyTree(self.root);
                    original = try self.readSide(reader, allocator, self.original_path, empty, null, false, null);
                    modified = try self.readSide(reader, allocator, self.modified_path, refs.right, refs.right, false, null);
                }
            },
        }
        return .{
            .original = original.text,
            .modified = modified.text,
            .original_available = original.available,
            .modified_available = modified.available,
            .original_resource = original.resource,
            .modified_resource = modified.resource,
        };
    }

    fn interface(self: *SnapshotRead) SnapshotSource {
        return .{ .context = self, .read = read, .destroy = destroy };
    }
};

/// A Git repository open is two phases: discover and read the initial
/// status on a worker, then publish the concrete repository and services
/// on the window. All process arguments are immutable captured values.
pub const RepositoryOpenRequest = struct {
    pub const OpenPhase = enum { discover_and_read, discover_root, read_trusted_root };
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    exe: []const u8,
    timeout: std.Io.Timeout,
    max_file_size: usize,
    path: []const u8,
    phase: OpenPhase = .discover_and_read,
    discovered: ?struct { root: []const u8, trust_folder: []const u8 } = null,
    init_branch: ?[]const u8 = null,
    result: ?struct { root: []const u8, state: git.GitRepositoryState } = null,
    disabled_reason: ?[]const u8 = null,

    fn create(cli: *const Git, path: []const u8) !*RepositoryOpenRequest {
        const self = try std.heap.page_allocator.create(RepositoryOpenRequest);
        errdefer std.heap.page_allocator.destroy(self);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        self.* = .{ .arena = undefined, .io = cli.io, .exe = try a.dupe(u8, cli.exe), .timeout = cli.timeout, .max_file_size = cli.max_file_size, .path = try a.dupe(u8, path) };
        self.arena = arena;
        return self;
    }

    pub fn discover(self: *RepositoryOpenRequest) !void {
        const a = self.arena.allocator();
        const reader = try Git.init(a, .{ .git_path = self.exe, .io = self.io });
        defer reader.deinit();
        defer if (reader.isDisabled()) {
            self.disabled_reason = a.dupe(u8, reader.disabledReason() orelse "git unavailable") catch null;
        };
        reader.timeout = self.timeout;
        reader.max_file_size = self.max_file_size;
        if (self.init_branch) |branch| try reader.initRepository(self.path, branch);
        const root = if (self.phase == .read_trusted_root) self.path else try reader.discover(self.path) orelse return error.NoRepository;
        if (self.phase == .discover_root) {
            // Model.openRepository asks about the folder containing the common
            // Git directory, which can differ from the checkout for submodules
            // and linked worktrees. Keep Git I/O on the discovery worker.
            const dot_git = try reader.getRepositoryDotGit(root);
            self.discovered = .{ .root = root, .trust_folder = std.fs.path.dirname(dot_git.common_path) orelse return error.NoRepository };
            return;
        }
        const state = try reader.status(root);
        self.result = .{ .root = root, .state = state };
    }

    pub fn captureResource(self: *RepositoryOpenRequest, uri: std.Uri) !*GitResourceRead {
        const result = self.result orelse return error.NoRepository;
        return GitResourceRead.create(self.io, self.exe, self.timeout, self.max_file_size, result.root, &result.state, uri);
    }

    pub fn destroy(self: *RepositoryOpenRequest) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

/// Immutable read/stat request for a registered Git filesystem resource.
pub const GitResourceRead = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    exe: []const u8,
    timeout: std.Io.Timeout,
    max_file_size: usize,
    root: []const u8,
    path: []const u8,
    relative: []const u8,
    ref: []const u8,
    submodule: bool,

    fn create(io: std.Io, exe: []const u8, timeout: std.Io.Timeout, max_file_size: usize, root: []const u8, state: *const git.GitRepositoryState, uri: std.Uri) !*GitResourceRead {
        const request = try std.heap.page_allocator.create(GitResourceRead);
        errdefer std.heap.page_allocator.destroy(request);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const git_uri = @import("uri.zig");
        const params = try git_uri.fromGitUri(a, uri);
        const relative = extpath.relativeToRoot(params.path, root) orelse return error.OutsideRepository;
        var ref: []const u8 = params.ref;
        if (git_uri.normalizeIndexStage(ref)) |stage| ref = try a.dupe(u8, &stage);
        if (std.mem.eql(u8, ref, "~")) {
            ref = "HEAD";
            for (state.index_changes) |change| {
                if (std.mem.eql(u8, change.path, relative)) {
                    ref = "";
                    break;
                }
            }
        }
        request.* = .{ .arena = undefined, .io = io, .exe = try a.dupe(u8, exe), .timeout = timeout, .max_file_size = max_file_size, .root = try a.dupe(u8, root), .path = params.path, .relative = relative, .ref = ref, .submodule = params.submoduleOf != null };
        request.arena = arena;
        return request;
    }

    pub fn read(self: *const GitResourceRead, allocator: Allocator) ![]u8 {
        const reader = try Git.init(allocator, .{ .git_path = self.exe, .io = self.io });
        defer reader.deinit();
        reader.timeout = self.timeout;
        reader.max_file_size = self.max_file_size;
        return if (self.submodule)
            reader.readSubmoduleDiff(self.root, self.relative, std.mem.eql(u8, self.ref, "index"))
        else
            reader.readGitBuffer(self.root, self.ref, self.relative);
    }

    pub fn stat(self: *const GitResourceRead, allocator: Allocator) !u64 {
        const reader = try Git.init(allocator, .{ .git_path = self.exe, .io = self.io });
        defer reader.deinit();
        reader.timeout = self.timeout;
        const ref = if (self.submodule and (std.mem.eql(u8, self.ref, "index") or std.mem.eql(u8, self.ref, "wt"))) "HEAD" else self.ref;
        return reader.getObjectSize(self.root, ref, self.relative);
    }

    pub fn destroy(self: *GitResourceRead) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

pub const Model = struct {
    allocator: Allocator,
    git: ?*Git = null,
    /// Initial selection for the current native SCM view. Ownership lives
    /// exclusively in open_repositories; each repository has a stable root.
    repository: ?*Repository = null,
    git_root: ?[]const u8 = null,
    open_repositories: std.ArrayList(*Repository) = .empty,
    on_did_open_repository: Emitter(*Repository),
    on_did_close_repository: Emitter(*Repository),
    repository_count_buffer: [32]u8 = undefined,
    repository_scans: std.ArrayList(*RepositoryScan) = .empty,
    pending_repository_scans: std.AutoHashMapUnmanaged(*RepositoryScan, void) = .empty,
    repository_scan_task: dispatch.Task = .{},
    pending_repository_openings: std.ArrayList(*PendingRepositoryOpen) = .empty,
    workspace_scans: std.ArrayList(*WorkspaceScan) = .empty,
    possible_paths: std.StringHashMapUnmanaged(void) = .empty,
    possible_task: dispatch.Task = .{},
    workspace_files: ?files.IFileService = null,
    active_repository_listener: ?@import("../../../vs/base/common/event.zig").SignalSubscription = null,
    workspace_listener: ?usize = null,
    workspace_binding: ?WorkspaceBinding = null,
    configuration_service: ?*ConfigurationService = null,
    configuration_listener: ?usize = null,
    repository_count_key: ?@import("../../../vs/platform/contextkey/common/contextkey.zig").IContextKey = null,
    git_missing_key: ?@import("../../../vs/platform/contextkey/common/contextkey.zig").IContextKey = null,
    merge_key: ?@import("../../../vs/platform/contextkey/common/contextkey.zig").IContextKey = null,
    rebase_key: ?@import("../../../vs/platform/contextkey/common/contextkey.zig").IContextKey = null,
    operation_in_progress_key: ?@import("../../../vs/platform/contextkey/common/contextkey.zig").IContextKey = null,

    pub fn init(allocator: Allocator) Model {
        return .{ .allocator = allocator, .on_did_open_repository = .init(allocator), .on_did_close_repository = .init(allocator) };
    }

    const RepositoryScan = struct {
        model: *Model,
        repository: *Repository,
        notification: ?INotificationService,
        open: *const fn (*anyopaque, []const u8) anyerror!void,
        context: *anyopaque,
        detect_submodules: bool,
        submodule_limit: usize,
        detect_worktrees: bool,
        worktree_limit: usize,
        limit_reached: bool = false,
        listener: ?usize = null,

        fn statusChanged(_: void, self: *RepositoryScan) !void {
            if (self.limit_reached) return;
            const state = self.repository.repository.stateRef();
            if ((!self.detect_submodules or state.submodules.len == 0) and (!self.detect_worktrees or state.is_worktree or state.worktrees.len == 0)) {
                _ = self.model.pending_repository_scans.remove(self);
                if (self.model.pending_repository_scans.count() == 0) self.model.repository_scan_task.schedule(null);
                return;
            }
            try self.model.pending_repository_scans.put(self.model.allocator, self, {});
            const queue = self.model.repository_scan_task.queue orelse return;
            self.model.repository_scan_task.schedule(time.milliTimestamp(queue.io) + 500);
        }

        fn scan(self: *RepositoryScan) !bool {
            const state = self.repository.repository.stateRef();
            const modules = if (self.detect_submodules) state.submodules else &.{};
            const worktrees = if (self.detect_worktrees and !state.is_worktree) state.worktrees else &.{};
            if (modules.len > self.submodule_limit) {
                self.limit_reached = true;
                if (self.notification) |notifications| {
                    const message = try std.fmt.allocPrint(self.model.allocator, "The \"{s}\" repository has {d} submodules which won't be opened automatically. You can still open each one individually by opening a file within.", .{ std.fs.path.basename(self.repository.root), modules.len });
                    defer self.model.allocator.free(message);
                    notifications.warn(.{ .text = message });
                }
            }
            if (worktrees.len > self.worktree_limit) {
                self.limit_reached = true;
                if (self.notification) |notifications| {
                    const message = try std.fmt.allocPrint(self.model.allocator, "The \"{s}\" repository has {d} worktrees which won't be opened automatically. You can still open each one individually by opening a file within.", .{ std.fs.path.basename(self.repository.root), worktrees.len });
                    defer self.model.allocator.free(message);
                    notifications.warn(.{ .text = message });
                }
            }
            if (self.limit_reached) {
                if (self.listener) |id| self.repository.on_did_run_git_status.unlisten(id);
                self.listener = null;
            }
            // Copy paths before opening: opening a nested repository can
            // dispatch status events and change the repository collection.
            var arena = std.heap.ArenaAllocator.init(self.model.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var paths: std.ArrayList([]const u8) = .empty;
            for (modules[0..@min(modules.len, self.submodule_limit)]) |module| {
                const path = try std.fs.path.join(a, &.{ self.repository.root, module.path });
                if (self.model.repositoryForRoot(path) != null) continue;
                try paths.append(a, path);
            }
            for (worktrees[0..@min(worktrees.len, self.worktree_limit)]) |worktree| {
                if (self.model.repositoryForRoot(worktree.path) != null) continue;
                try paths.append(a, try a.dupe(u8, worktree.path));
            }
            const before = self.model.open_repositories.items.len;
            for (paths.items) |path| try self.open(self.context, path);
            return before != self.model.open_repositories.items.len;
        }

        fn dispose(self: *RepositoryScan) void {
            _ = self.model.pending_repository_scans.remove(self);
            if (self.listener) |id| self.repository.on_did_run_git_status.unlisten(id);
            self.model.allocator.destroy(self);
        }
    };

    pub const RepositoryOpenListener = struct {
        context: *anyopaque,
        publish: *const fn (*anyopaque, *RepositoryOpenRequest) anyerror!void,
    };

    pub const WorkspaceHost = struct {
        context: *anyopaque,
        open_repository: *const fn (*anyopaque, []const u8) anyerror!void,
        close_repository: *const fn (*anyopaque, *Repository) void,
        init_repository: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
        configuration_changed: ?*const fn (*anyopaque) anyerror!void = null,
    };

    const WorkspaceBinding = struct {
        workspace: *workspace_context.WorkspaceContextService,
        editors: editor_service.IEditorService,
        host: WorkspaceHost,
        visible_listener: @import("../../../vs/base/common/event.zig").SignalSubscription,
        listener: @import("../../../vs/base/common/event.zig").SignalSubscription,
    };

    pub fn bindWorkspace(self: *Model, workspace: *workspace_context.WorkspaceContextService, editors: editor_service.IEditorService, host: WorkspaceHost) !void {
        if (self.workspace_binding) |binding| {
            if (binding.workspace == workspace) return;
            binding.listener.dispose();
            binding.visible_listener.dispose();
            self.workspace_binding = null;
        }
        const visible = try editors.on_did_visible_editors_change.listenSignal(self, onDidChangeVisibleTextEditors);
        errdefer visible.dispose();
        self.workspace_binding = .{
            .visible_listener = visible,
            .workspace = workspace,
            .editors = editors,
            .host = host,
            .listener = try workspace.on_did_change_workspace_folders.listenDisposable(self, onDidChangeWorkspaceFolders),
        };
        errdefer {
            self.workspace_binding.?.listener.dispose();
            self.workspace_binding = null;
        }
        if (host.configuration_changed == null) try self.onDidChangeVisibleTextEditors();
    }

    pub fn unbindWorkspace(self: *Model) void {
        if (self.workspace_binding) |binding| {
            binding.listener.dispose();
            binding.visible_listener.dispose();
            self.workspace_binding = null;
        }
    }

    pub fn watchWorkspace(self: *Model, service: files.IFileService, window: *WindowQueue) !void {
        self.workspace_listener = try service.on_did_files_change.listen(self, onPossibleGitRepositoryChange);
        self.workspace_files = service;
        self.possible_task = .{ .queue = window, .context = self, .run = scanPossibleRepositories };
    }

    fn onPossibleGitRepositoryChange(event: files.FileChangesEvent, self: *Model) !void {
        const binding = self.workspace_binding orelse return;
        if (self.configuration_service) |settings| {
            if (settings.getValue("git.autoRepositoryDetection", .{})) |v| if (v.* == .bool and !v.bool) return;
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        for (try event.nativeFileChanges(a)) |change| {
            const marker = std.mem.find(u8, change.resource, std.fs.path.sep_str ++ ".git") orelse continue;
            const root = std.fs.path.dirname(change.resource[0 .. marker + 5]) orelse continue;
            if (self.getRepository(change.resource) != null) continue;
            for (binding.workspace.getWorkspace().folders.items) |folder| {
                if (!try git_util.isDescendant(a, folder.resource, root)) continue;
                try self.eventuallyScanPossibleGitRepository(root, time.milliTimestamp(self.possible_task.queue.?.io));
                break;
            }
        }
    }

    fn eventuallyScanPossibleGitRepository(self: *Model, root: []const u8, now: i64) !void {
        // Git init can write multiple files under the same .git directory.
        // The set deduplicates roots, while every event restarts the debounce.
        if (!self.possible_paths.contains(root)) {
            const copy = try self.allocator.dupe(u8, root);
            errdefer self.allocator.free(copy);
            try self.possible_paths.put(self.allocator, copy, {});
        }
        self.possible_task.schedule(now + 500);
    }

    fn scanPossibleRepositories(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Model = @ptrCast(@alignCast(context));
        const binding = self.workspace_binding orelse return false;
        var paths = self.possible_paths;
        self.possible_paths = .empty;
        defer paths.deinit(self.allocator);
        var it = paths.keyIterator();
        while (it.next()) |path| {
            defer self.allocator.free(path.*);
            for (binding.workspace.getWorkspace().folders.items) |folder| {
                if (!(git_util.isDescendant(self.allocator, folder.resource, path.*) catch false)) continue;
                binding.host.open_repository(binding.host.context, path.*) catch {};
                break;
            }
        }
        return false;
    }

    pub fn cancelDiscovery(self: *Model) void {
        if (self.active_repository_listener) |listener| listener.dispose();
        self.active_repository_listener = null;
        if (self.workspace_listener) |listener| self.workspace_files.?.on_did_files_change.unlisten(listener);
        self.workspace_listener = null;
        self.workspace_files = null;
        self.possible_task.schedule(null);
        var paths = self.possible_paths.keyIterator();
        while (paths.next()) |path| self.allocator.free(path.*);
        self.possible_paths.clearAndFree(self.allocator);
        while (self.workspace_scans.pop()) |scan| scan.cancel();
        self.workspace_scans.clearAndFree(self.allocator);
        while (self.pending_repository_openings.pop()) |pending| pending.cancel();
        self.repository_scan_task.schedule(null);
    }

    pub fn doInitialScan(self: *Model) !void {
        const binding = self.workspace_binding orelse return;
        try self.onDidChangeVisibleTextEditors();
        for (binding.workspace.getWorkspace().folders.items) |folder| {
            try binding.host.open_repository(binding.host.context, folder.resource);
            try self.scanWorkspaceFolder(folder.resource);
        }
    }

    fn scanWorkspaceFolder(self: *Model, root: []const u8) !void {
        var max_depth: usize = 1;
        var ignored: []const std.json.Value = &.{};
        var explicit: []const std.json.Value = &.{};
        if (self.configuration_service) |settings| {
            if (settings.getValue("git.autoRepositoryDetection", .{})) |value| {
                if (value.* == .bool and !value.bool) return;
                if (value.* == .string and !std.mem.eql(u8, value.string, "subFolders")) return;
            }
            if (settings.getValue("git.repositoryScanMaxDepth", .{ .resource = root })) |value| {
                if (value.* == .integer) max_depth = if (value.integer == -1) std.math.maxInt(usize) else @intCast(@max(0, value.integer));
            }
            if (settings.getValue("git.repositoryScanIgnoredFolders", .{ .resource = root })) |value| {
                if (value.* == .array) ignored = value.array.items;
            }
            if (settings.getValue("git.scanRepositories", .{ .resource = root })) |value| {
                if (value.* == .array) explicit = value.array.items;
            }
        }
        const queue = self.possible_task.queue orelse return;
        const scan = try self.allocator.create(WorkspaceScan);
        scan.* = .{
            .owner = self,
            .root = undefined,
            .max_depth = max_depth,
            .arena = .init(std.heap.page_allocator),
            .io = queue.workerIo(),
            .completion = .{ .queue = queue, .context = scan, .run = WorkspaceScan.complete, .progress = true },
        };
        errdefer scan.destroy();
        const a = scan.arena.allocator();
        scan.root = try a.dupe(u8, root);
        for (ignored) |name| if (name == .string) try scan.ignored.append(a, try a.dupe(u8, name.string));
        for (explicit) |item| {
            if (item != .string or std.fs.path.isAbsolute(item.string) or std.mem.eql(u8, item.string, ".git")) continue;
            try scan.paths.append(a, try std.fs.path.resolve(a, &.{ root, item.string }));
        }
        try self.workspace_scans.append(self.allocator, scan);
        errdefer _ = self.workspace_scans.pop();
        scan.future = try queue.io.concurrent(WorkspaceScan.run, .{scan});
    }

    // Only the window reads settings and publishes discoveries. Directory
    // traversal can be unbounded when repositoryScanMaxDepth is -1.
    const WorkspaceScan = struct {
        owner: *Model,
        root: []const u8,
        max_depth: usize,
        arena: std.heap.ArenaAllocator,
        io: std.Io,
        ignored: std.ArrayList([]const u8) = .empty,
        paths: std.ArrayList([]const u8) = .empty,
        completion: dispatch.Task,
        future: std.Io.Future(void) = undefined,
        canceled: std.atomic.Value(bool) = .init(false),

        fn run(self: *WorkspaceScan) void {
            defer self.completion.post();
            dispatch.workerCall(self.completion.queue.?.io, traverse, .{self}) catch {};
        }

        fn traverse(self: *WorkspaceScan) !void {
            const a = self.arena.allocator();
            const Folder = struct { path: []const u8, depth: usize };
            var folders: std.ArrayList(Folder) = .empty;
            try folders.append(a, .{ .path = self.root, .depth = 0 });
            var i: usize = 0;
            while (i < folders.items.len and !self.canceled.load(.acquire)) : (i += 1) {
                const folder = folders.items[i];
                var dir = std.Io.Dir.cwd().openDir(self.io, folder.path, .{ .iterate = true }) catch continue;
                defer dir.close(self.io);
                if (folder.depth != 0) {
                    if (dir.access(self.io, ".git", .{})) |_| try self.paths.append(a, folder.path) else |_| {}
                }
                if (folder.depth == self.max_depth) continue;
                var it = dir.iterate();
                children: while (it.next(self.io) catch null) |entry| {
                    if (self.canceled.load(.acquire)) return;
                    if (entry.kind != .directory or std.mem.eql(u8, entry.name, ".git")) continue;
                    for (self.ignored.items) |name| if (try git_util.pathEquals(a, name, entry.name)) continue :children;
                    try folders.append(a, .{ .path = try std.fs.path.join(a, &.{ folder.path, entry.name }), .depth = folder.depth + 1 });
                }
            }
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *WorkspaceScan = @ptrCast(@alignCast(context));
            self.future.await(self.completion.queue.?.io);
            defer self.destroy();
            for (self.owner.workspace_scans.items, 0..) |candidate, index| {
                if (candidate == self) {
                    _ = self.owner.workspace_scans.swapRemove(index);
                    break;
                }
            }
            const binding = self.owner.workspace_binding orelse return false;
            for (self.paths.items) |path| binding.host.open_repository(binding.host.context, path) catch {};
            return false;
        }

        fn cancel(self: *WorkspaceScan) void {
            self.canceled.store(true, .release);
            self.completion.detach();
            self.future.cancel(self.completion.queue.?.io);
            self.destroy();
        }

        fn destroy(self: *WorkspaceScan) void {
            self.arena.deinit();
            self.owner.allocator.destroy(self);
        }
    };

    fn onDidChangeVisibleTextEditors(self: *Model) !void {
        const binding = self.workspace_binding orelse return;
        if (self.configuration_service) |config| {
            if (config.getValue("git.autoRepositoryDetection", .{})) |value| {
                const detect = switch (value.*) {
                    .bool => |enabled| enabled,
                    .string => |mode| std.mem.eql(u8, mode, "openEditors"),
                    else => false,
                };
                if (!detect) return;
            }
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        for (try binding.editors.getVisibleTextResources(a)) |uri| {
            if (!std.mem.eql(u8, uri.scheme, "file")) continue;
            const path = try @import("../../../vs/base/common/stdUri.zig").fsPath(uri, a);
            if (self.getRepository(path) != null) continue;
            try binding.host.open_repository(binding.host.context, std.fs.path.dirname(path) orelse continue);
        }
    }

    fn onDidChangeWorkspaceFolders(change: workspace_context.WorkspaceFoldersChangeEvent, self: *Model) !void {
        const binding = self.workspace_binding orelse return;
        // Preserve repositories still in use by visible text editors (both
        // sides of a diff, including Git virtual documents) or contained by
        // another remaining workspace folder.
        if (change.removed.len > 0) {
            const resources = try binding.editors.getVisibleTextResources(self.allocator);
            defer self.allocator.free(resources);
            var active: std.AutoHashMapUnmanaged(*Repository, void) = .empty;
            defer active.deinit(self.allocator);
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            for (resources) |resource| {
                const path = if (std.mem.eql(u8, resource.scheme, "git")) blk: {
                    const params = @import("uri.zig").fromGitUri(scratch.allocator(), resource) catch continue;
                    break :blk params.path;
                } else try @import("../../../vs/base/common/stdUri.zig").fsPath(resource, scratch.allocator());
                if (self.getRepository(path)) |repository| try active.put(self.allocator, repository, {});
            }
            var to_close: std.AutoHashMapUnmanaged(*Repository, void) = .empty;
            defer to_close.deinit(self.allocator);
            for (change.removed) |folder| {
                for (self.workspace_scans.items, 0..) |scan, i| {
                    if (!try git_util.pathEquals(self.allocator, folder.resource, scan.root)) continue;
                    _ = self.workspace_scans.swapRemove(i);
                    scan.cancel();
                    break;
                }
                var i = self.pending_repository_openings.items.len;
                while (i > 0) {
                    i -= 1;
                    const pending = self.pending_repository_openings.items[i];
                    if (!try git_util.isDescendant(self.allocator, folder.resource, pending.request.path)) continue;
                    _ = self.pending_repository_openings.swapRemove(i);
                    pending.cancel();
                }
                const repository = self.getRepository(folder.resource) orelse continue;
                if (active.contains(repository)) continue;
                var contained = false;
                for (binding.workspace.getWorkspace().folders.items) |remaining| {
                    if (try git_util.isDescendant(self.allocator, remaining.resource, repository.root)) {
                        contained = true;
                        break;
                    }
                }
                if (!contained) try to_close.put(self.allocator, repository, {});
            }
            var iterator = to_close.keyIterator();
            while (iterator.next()) |repository| binding.host.close_repository(binding.host.context, repository.*);
        }
        for (change.added) |folder| {
            if (self.getRepository(folder.resource) == null) try binding.host.open_repository(binding.host.context, folder.resource);
        }
    }

    const PendingRepositoryOpen = struct {
        owner: *Model,
        request: *RepositoryOpenRequest,
        listener: RepositoryOpenListener,
        completion: dispatch.Task,
        future: std.Io.Future(void) = undefined,

        fn run(self: *PendingRepositoryOpen) void {
            defer self.completion.post();
            dispatch.workerCall(self.completion.queue.?.io, RepositoryOpenRequest.discover, .{self.request}) catch {};
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *PendingRepositoryOpen = @ptrCast(@alignCast(context));
            self.future.await(self.completion.queue.?.io);
            defer self.destroy();
            const owner = self.owner;
            owner.removePendingRepositoryOpen(self);
            const before = owner.open_repositories.items.len;
            self.listener.publish(self.listener.context, self.request) catch return false;
            return before != owner.open_repositories.items.len;
        }

        fn cancel(self: *PendingRepositoryOpen) void {
            // Retire the delivery before joining the subprocess worker.
            self.completion.detach();
            self.future.cancel(self.completion.queue.?.io);
            self.destroy();
        }

        fn destroy(self: *PendingRepositoryOpen) void {
            self.request.destroy();
            std.heap.page_allocator.destroy(self);
        }
    };

    fn removePendingRepositoryOpen(self: *Model, pending: *PendingRepositoryOpen) void {
        for (self.pending_repository_openings.items, 0..) |candidate, index| {
            if (candidate != pending) continue;
            _ = self.pending_repository_openings.orderedRemove(index);
            return;
        }
    }

    pub fn cancelRepositoryOpen(self: *Model, path: []const u8) void {
        for (self.pending_repository_openings.items) |pending| {
            if (!(git_util.pathEquals(self.allocator, pending.request.path, path) catch false)) continue;
            self.removePendingRepositoryOpen(pending);
            pending.cancel();
            return;
        }
    }

    /// Repository scans use the same immutable discovery/status capture as a
    /// Git virtual-document read, with completion delivered on the window.
    pub fn requestRepositoryOpen(self: *Model, path: []const u8, options: OpenOptions, listener: RepositoryOpenListener) !void {
        if (self.repositoryForRoot(path) != null) return;
        for (self.pending_repository_openings.items) |pending| {
            if (git_util.pathEquals(self.allocator, pending.request.path, path) catch false) return;
        }
        const request = (try self.captureRepositoryOpen(path, options)) orelse return;
        errdefer request.destroy();
        const pending = try std.heap.page_allocator.create(PendingRepositoryOpen);
        errdefer std.heap.page_allocator.destroy(pending);
        if (options.init_branch) |branch| request.init_branch = try request.arena.allocator().dupe(u8, branch);
        request.phase = options.phase;
        request.io = options.window.workerIo();
        pending.* = .{
            .owner = self,
            .request = request,
            .listener = listener,
            .completion = .{ .queue = options.window, .context = pending, .run = PendingRepositoryOpen.complete, .progress = true },
        };
        try self.pending_repository_openings.append(self.allocator, pending);
        errdefer self.removePendingRepositoryOpen(pending);
        pending.future = try options.window.io.concurrent(PendingRepositoryOpen.run, .{pending});
    }

    pub const OpenOptions = struct {
        phase: RepositoryOpenRequest.OpenPhase = .discover_and_read,
        init_branch: ?[]const u8 = null,
        io: std.Io,
        configuration: ?*ConfigurationService = null,
        context_keys: ?@import("../../../vs/platform/contextkey/common/contextkey.zig").IContextKeyService = null,
        window: *WindowQueue,
        host_service: ?@import("../../../vs/workbench/services/host/browser/host.zig").IHostService = null,
        host: repository_mod.Host,
        on_disabled: ?*const fn (?*anyopaque, []const u8) void = null,
        on_disabled_context: ?*anyopaque = null,
        scan_repository: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
        notifications: ?INotificationService = null,
    };

    fn ensureGit(self: *Model, open_options: OpenOptions) !?*Git {
        if (open_options.context_keys) |keys| {
            if (self.repository_count_key == null) self.repository_count_key = try keys.createKey("gitOpenRepositoryCount", .{ .string = "0" });
            if (self.git_missing_key == null) self.git_missing_key = try keys.createKey("git.missing", .{ .boolean = false });
            if (self.merge_key == null) self.merge_key = try keys.createKey("gitMergeInProgress", .{ .boolean = false });
            if (self.rebase_key == null) self.rebase_key = try keys.createKey("gitRebaseInProgress", .{ .boolean = false });
            if (self.operation_in_progress_key == null) self.operation_in_progress_key = try keys.createKey("operationInProgress", .{ .boolean = false });
        }
        if (open_options.configuration) |configuration| {
            if (!configuration.getBool("git.enabled", true)) return null;
        }
        var options = git.Options{
            .git_path = null,
            .enabled = true,
            .timeout_ms = 5000,
            .io = open_options.io,
            .on_disabled = open_options.on_disabled,
            .on_disabled_context = open_options.on_disabled_context,
        };
        if (open_options.configuration) |configuration| {
            if (configuration.getValue("git.path", .{})) |value| {
                switch (value.*) {
                    .string => |text| options.git_path = text,
                    else => {},
                }
            }
            if (configuration.getValue("diffEditor.maxFileSize", .{})) |value| {
                const megabytes: f64 = switch (value.*) {
                    .integer => |number| @floatFromInt(number),
                    .float => |number| number,
                    else => 50,
                };
                if (std.math.isFinite(megabytes)) {
                    // diffEditor.maxFileSize is a non-negative MB value;
                    // zero means unlimited. Saturate before converting to a
                    // process-output byte limit on the native platform.
                    const bounded = std.math.clamp(megabytes, 0, @as(f64, 1 << 30));
                    options.max_file_size_kb = @intFromFloat(@min(@floor(bounded) * 1024, @as(f64, @floatFromInt(std.math.maxInt(usize) / 1024))));
                }
            }
        }
        const cli = self.git orelse blk: {
            const value = Git.init(self.allocator, options) catch return null;
            self.git = value;
            break :blk value;
        };
        if (cli.isDisabled()) {
            if (self.git_missing_key) |key| key.set(.{ .boolean = true });
            return null;
        }
        return cli;
    }

    pub fn openRepository(self: *Model, repo_path: []const u8, open_options: OpenOptions) !?*Repository {
        if (self.repositoryForRoot(repo_path)) |provider| return provider;
        const cli = (try self.ensureGit(open_options)) orelse return null;
        const opened = (cli.openRepository(repo_path) catch null) orelse {
            if (cli.isDisabled()) if (self.git_missing_key) |key| key.set(.{ .boolean = true });
            return null;
        };
        return self.publishOpenedRepository(cli, opened.root_path, open_options);
    }

    pub fn captureRepositoryOpen(self: *Model, path: []const u8, open_options: OpenOptions) !?*RepositoryOpenRequest {
        const cli = (try self.ensureGit(open_options)) orelse return null;
        return try RepositoryOpenRequest.create(cli, path);
    }

    pub fn publishRepositoryOpen(self: *Model, request: *RepositoryOpenRequest, options: OpenOptions) !?*Repository {
        const cli = self.git orelse return null;
        if (request.disabled_reason) |reason| {
            cli.markUnavailable(reason);
            if (self.git_missing_key) |key| key.set(.{ .boolean = true });
            return null;
        }
        const result = request.result orelse return null;
        if (self.repositoryForRoot(result.root)) |provider| return provider;
        _ = try cli.adoptRepository(result.root, result.state);
        return self.publishOpenedRepository(cli, result.root, options);
    }

    fn publishOpenedRepository(self: *Model, cli: *Git, root: []const u8, open_options: OpenOptions) !?*Repository {
        if (self.repositoryForRoot(root)) |provider| return provider;
        const concrete = cli.repositoryForRoot(root) orelse return null;
        const provider = try Repository.create(self.allocator, cli, concrete, root, open_options.host);
        errdefer provider.destroy();
        provider.setOperationObserver(.{ .context = self, .notify = operationStateChanged });
        provider.attachWindow(open_options.window);
        _ = try provider.on_did_run_git_status.listen(self, repositoryStatusChanged);
        if (open_options.host_service) |host| try provider.attachHostService(host);
        try provider.setConfiguration(open_options.configuration);
        try self.open_repositories.append(self.allocator, provider);
        errdefer _ = self.open_repositories.pop();
        try self.attachRepositoryScan(provider, open_options);
        if (self.repository == null) {
            self.repository = provider;
            self.git_root = provider.root;
        }
        self.updateRepositoryCount();
        self.updateOperationInProgress();
        self.on_did_open_repository.fire(provider) catch {};
        return provider;
    }

    fn attachRepositoryScan(self: *Model, provider: *Repository, options: OpenOptions) !void {
        const open = options.scan_repository orelse return;
        var detect_submodules = true;
        var submodule_limit: usize = 10;
        var detect_worktrees = false;
        var worktree_limit: usize = 50;
        if (options.configuration) |config| {
            if (config.getValue("git.detectSubmodules", .{ .resource = provider.root })) |value| {
                if (value.* == .bool) detect_submodules = value.bool;
            }
            if (config.getValue("git.detectSubmodulesLimit", .{ .resource = provider.root })) |value| {
                if (value.* == .integer) submodule_limit = @intCast(@max(value.integer, 0));
            }
            if (config.getValue("git.detectWorktrees", .{ .resource = provider.root })) |value| {
                if (value.* == .bool) detect_worktrees = value.bool;
            }
            if (config.getValue("git.detectWorktreesLimit", .{ .resource = provider.root })) |value| {
                if (value.* == .integer) worktree_limit = @intCast(@max(value.integer, 0));
            }
        }
        if (!detect_submodules and !detect_worktrees) return;
        if (self.repository_scan_task.queue == null) self.repository_scan_task = .{ .queue = options.window, .context = self, .run = scanRepositories };
        const binding = try self.allocator.create(RepositoryScan);
        binding.* = .{ .model = self, .repository = provider, .notification = options.notifications, .open = open, .context = options.host.context, .detect_submodules = detect_submodules, .submodule_limit = submodule_limit, .detect_worktrees = detect_worktrees, .worktree_limit = worktree_limit };
        errdefer binding.dispose();
        binding.listener = try provider.on_did_run_git_status.listen(binding, RepositoryScan.statusChanged);
        try self.repository_scans.append(self.allocator, binding);
        errdefer _ = self.repository_scans.pop();
        try RepositoryScan.statusChanged({}, binding);
    }

    fn scanRepositories(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Model = @ptrCast(@alignCast(context));
        var pending = self.pending_repository_scans;
        self.pending_repository_scans = .empty;
        defer pending.deinit(self.allocator);
        var iterator = pending.keyIterator();
        var changed = false;
        while (iterator.next()) |binding| {
            changed = (binding.*.scan() catch false) or changed;
        }
        return changed;
    }

    fn repositoryStatusChanged(_: void, self: *Model) !void {
        self.updateBranchContext();
    }

    fn updateBranchContext(self: *Model) void {
        const state = if (self.repository) |repo| repo.repository.stateRef() else null;
        if (self.merge_key) |key| key.set(.{ .boolean = if (state) |s| s.merge_in_progress else false });
        if (self.rebase_key) |key| key.set(.{ .boolean = if (state) |s| s.rebase_in_progress else false });
    }

    fn updateRepositoryCount(self: *Model) void {
        self.updateBranchContext();
        if (self.repository_count_key) |key| {
            const value = std.fmt.bufPrint(&self.repository_count_buffer, "{d}", .{self.open_repositories.items.len}) catch return;
            key.set(.{ .string = value });
        }
    }

    pub fn closeRepository(self: *Model, provider: *Repository) void {
        for (self.open_repositories.items, 0..) |candidate, index| {
            if (candidate != provider) continue;
            _ = self.open_repositories.orderedRemove(index);
            for (self.repository_scans.items, 0..) |binding, i| {
                if (binding.repository != provider) continue;
                _ = self.repository_scans.orderedRemove(i);
                binding.dispose();
                break;
            }
            if (self.repository == provider) {
                self.repository = if (self.open_repositories.items.len > 0) self.open_repositories.items[0] else null;
                self.git_root = if (self.repository) |selected| selected.root else null;
            }
            self.updateRepositoryCount();
            self.on_did_close_repository.fire(provider) catch {};
            const concrete = provider.repository;
            provider.destroy();
            if (self.git) |cli| cli.removeRepository(concrete);
            self.updateOperationInProgress();
            return;
        }
    }

    fn operationStateChanged(context: *anyopaque) void {
        const self: *Model = @ptrCast(@alignCast(context));
        self.updateOperationInProgress();
    }

    fn updateOperationInProgress(self: *Model) void {
        const key = self.operation_in_progress_key orelse return;
        var active = false;
        for (self.open_repositories.items) |provider| {
            if (provider.operations.shouldDisableCommands()) active = true;
        }
        key.set(.{ .boolean = active });
    }

    pub fn repositories(self: *const Model) []const *Repository {
        return self.open_repositories.items;
    }

    pub fn watchActiveRepository(self: *Model, views: *scm.ISCMViewService) !void {
        const next = try views.on_did_change_active_repository.listenDisposable(self, onActiveRepositoryChanged);
        if (self.active_repository_listener) |previous| previous.dispose();
        self.active_repository_listener = next;
        try onActiveRepositoryChanged(views.activeRepository(), self);
    }

    fn onActiveRepositoryChanged(active: ?scm.ActiveRepository, self: *Model) !void {
        const id = if (active) |entry| entry.repository.id else null;
        defer self.updateBranchContext();
        self.repository = null;
        if (id) |provider_id| {
            for (self.open_repositories.items) |provider| {
                if (std.mem.eql(u8, provider.id, provider_id)) {
                    self.repository = provider;
                    break;
                }
            }
        }
        self.git_root = if (self.repository) |provider| provider.root else null;
    }

    pub fn repositoryForRoot(self: *const Model, path: []const u8) ?*Repository {
        for (self.open_repositories.items) |provider| {
            if (git_util.pathEquals(self.allocator, path, provider.root) catch false) return provider;
        }
        return null;
    }

    /// Upstream getOpenRepository prefers the most deeply nested open root.
    /// A relative path is only meaningful for the existing selected view.
    pub fn getRepository(self: *const Model, path: []const u8) ?*Repository {
        if (!std.fs.path.isAbsolute(path)) return self.repository;
        var result: ?*Repository = null;
        for (self.open_repositories.items) |provider| {
            if (!(git_util.pathEquals(self.allocator, path, provider.root) catch false) and !(git_util.isDescendant(self.allocator, provider.root, path) catch false)) continue;
            if (provider.containsSubmodule(path)) continue;
            if (result == null or provider.root.len > result.?.root.len) result = provider;
        }
        return result;
    }

    fn onDidChangeConfiguration(change: @import("../../../vs/platform/configuration/common/configuration.zig").Change, self: *Model) !void {
        const binding = self.workspace_binding orelse return;
        if (@import("../../../vs/platform/configuration/common/configuration.zig").affectsConfiguration(change, "git.enabled")) {
            if (binding.host.configuration_changed) |notify| try notify(binding.host.context);
        }
    }

    pub fn detachConfiguration(self: *Model) void {
        if (self.configuration_listener) |id| self.configuration_service.?.unlistenConfigurationChange(id);
        self.configuration_listener = null;
        self.configuration_service = null;
        for (self.open_repositories.items) |provider| provider.detachConfiguration();
    }

    pub fn setConfiguration(self: *Model, config: ?*ConfigurationService) !void {
        self.detachConfiguration();
        self.configuration_service = config;
        if (config) |service| self.configuration_listener = try service.listenConfigurationChange(self, onDidChangeConfiguration);
        for (self.open_repositories.items) |provider| try provider.setConfiguration(config);
    }

    fn captureSnapshot(self: *Model, io: std.Io, root: []const u8, path: []const u8, original_path: []const u8, modified_path: []const u8) !*SnapshotRead {
        const cli = self.git orelse return error.NoGit;
        const request = try std.heap.page_allocator.create(SnapshotRead);
        errdefer std.heap.page_allocator.destroy(request);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        request.* = .{
            .arena = undefined,
            .io = io,
            .exe = try allocator.dupe(u8, cli.exe),
            .timeout = cli.timeout,
            .max_file_size = cli.max_file_size,
            .root = try allocator.dupe(u8, root),
            .path = try allocator.dupe(u8, path),
            .original_path = try allocator.dupe(u8, original_path),
            .modified_path = try allocator.dupe(u8, modified_path),
            .source = undefined,
        };
        request.arena = arena;
        return request;
    }

    pub fn snapshotSource(self: *Model, io: std.Io, path: []const u8, working: ?[]const u8, left: git.DiffRef, right: git.DiffRef, has_diff: bool) !SnapshotSource {
        const repository = self.getRepository(path) orelse return error.NoRepository;
        const root = repository.root;
        const relative = extpath.relativeToRoot(path, root) orelse return error.OutsideRepository;
        const request = try self.captureSnapshot(io, root, path, relative, relative);
        errdefer SnapshotRead.destroy(request);
        request.source = .{ .refs = .{
            .working = if (working) |text| try request.arena.allocator().dupe(u8, text) else null,
            .left = left,
            .right = right,
            .has_diff = has_diff,
        } };
        return request.interface();
    }

    pub fn revisionSnapshotSource(self: *Model, io: std.Io, path: []const u8, original_path: ?[]const u8, left: ?[]const u8, right: []const u8) !SnapshotSource {
        const repository = self.getRepository(path) orelse return error.NoRepository;
        const root = repository.root;
        const relative_right = if (std.fs.path.isAbsolute(path)) extpath.relativeToRoot(path, root) orelse return error.OutsideRepository else path;
        const relative_left = if (original_path) |value|
            if (std.fs.path.isAbsolute(value)) extpath.relativeToRoot(value, root) orelse relative_right else value
        else
            relative_right;
        const request = try self.captureSnapshot(io, root, path, relative_left, relative_right);
        errdefer SnapshotRead.destroy(request);
        const allocator = request.arena.allocator();
        request.source = .{ .revisions = .{
            .left = if (left) |revision| try allocator.dupe(u8, revision) else null,
            .right = try allocator.dupe(u8, right),
        } };
        return request.interface();
    }

    /// Capture repository/ref policy on the window thread; the Git file
    /// provider reads or stats this immutable request on its own boundary.
    pub fn captureGitResource(self: *Model, io: std.Io, uri: std.Uri) !*GitResourceRead {
        if (!std.mem.eql(u8, uri.scheme, "git")) return error.UnsupportedDiffResourceScheme;
        const cli = self.git orelse return error.NoGit;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const params = try @import("uri.zig").fromGitUri(scratch.allocator(), uri);
        const repository = (if (params.submoduleOf) |parent| self.repositoryForRoot(parent) else self.getRepository(params.path)) orelse return error.NoRepository;
        return GitResourceRead.create(io, cli.exe, cli.timeout, cli.max_file_size, repository.root, repository.repository.stateRef(), uri);
    }

    pub fn resolveDiffTexts(self: *Model, path: []const u8, working: ?[]const u8, left: git.DiffRef, right: git.DiffRef) !git.ResolvedDiffTexts {
        const repository = self.getRepository(path) orelse return error.NoRepository;
        const root = repository.root;
        const relative = extpath.relativeToRoot(path, root) orelse return error.OutsideRepository;
        const cli = self.git orelse return error.NoGit;
        return cli.resolveDiffTexts(root, relative, working, left, right);
    }

    pub fn resolveRefDiffTexts(
        self: *Model,
        path: []const u8,
        original_path: ?[]const u8,
        left_rev: ?[]const u8,
        right_rev: []const u8,
    ) !git.ResolvedDiffTexts {
        const repository = self.getRepository(path) orelse return error.NoRepository;
        const root = repository.root;
        const cli = self.git orelse return error.NoGit;
        const relative_right = if (std.fs.path.isAbsolute(path))
            extpath.relativeToRoot(path, root) orelse return error.OutsideRepository
        else
            path;
        const relative_left = if (original_path) |value|
            if (std.fs.path.isAbsolute(value))
                extpath.relativeToRoot(value, root) orelse relative_right
            else
                value
        else
            relative_right;

        const left_text = if (left_rev) |revision| blk: {
            const value = cli.readRefAt(self.allocator, root, relative_left, revision) catch null;
            break :blk value orelse try self.allocator.dupe(u8, "");
        } else try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(left_text);
        const right_text = blk: {
            const value = cli.readRefAt(self.allocator, root, relative_right, right_rev) catch null;
            break :blk value orelse try self.allocator.dupe(u8, "");
        };
        return .{ .original = left_text, .modified = right_text };
    }

    /// Source Control unregisters its provider before releasing the model.
    /// Reset makes the single-workspace extension reusable after a workspace
    /// or git.enabled change.
    pub fn deinit(self: *Model) void {
        self.detachConfiguration();
        if (self.workspace_binding) |binding| {
            binding.listener.dispose();
            binding.visible_listener.dispose();
        }
        if (self.repository_count_key) |key| key.reset();
        if (self.git_missing_key) |key| key.reset();
        if (self.operation_in_progress_key) |key| key.reset();
        if (self.merge_key) |key| key.reset();
        if (self.rebase_key) |key| key.reset();
        self.cancelDiscovery();
        self.pending_repository_openings.deinit(self.allocator);
        for (self.repository_scans.items) |binding| binding.dispose();
        self.repository_scans.deinit(self.allocator);
        self.pending_repository_scans.deinit(self.allocator);
        for (self.open_repositories.items) |provider| {
            self.on_did_close_repository.fire(provider) catch {};
            provider.destroy();
        }
        self.open_repositories.deinit(self.allocator);
        self.on_did_open_repository.deinit();
        self.on_did_close_repository.deinit();
        if (self.git) |cli| cli.deinit();
        self.* = init(self.allocator);
    }
};

test "Model waits for the last change within a possible Git repository" {
    var window = WindowQueue{ .io = std.testing.io };
    var model = Model.init(std.testing.allocator);
    defer model.deinit();
    model.possible_task = .{ .queue = &window, .context = &model, .run = Model.scanPossibleRepositories };
    try model.eventuallyScanPossibleGitRepository("added", 1000);
    try model.eventuallyScanPossibleGitRepository("added", 1400);
    try std.testing.expectEqual(1, model.possible_paths.count());
    try std.testing.expectEqual(400, window.nextTimeout(1500, 1000));
    try std.testing.expectEqual(0, window.nextTimeout(1900, 1000));
    model.cancelDiscovery();
    try std.testing.expectEqual(1000, window.nextTimeout(1900, 1000));
}

test "Model disposal cancels in-flight repository discovery before publishing" {
    const testing = std.testing;
    const io = testing.io;
    const Probe = struct {
        started: std.atomic.Value(bool) = .init(false),
        canceled: std.atomic.Value(bool) = .init(false),
        published: bool = false,

        fn wait(self: *@This(), worker_io: std.Io) std.Io.Cancelable!void {
            self.started.store(true, .release);
            try worker_io.sleep(.fromMilliseconds(5000), .awake);
        }

        fn run(self: *@This(), pending: *Model.PendingRepositoryOpen) void {
            defer pending.completion.post();
            dispatch.workerCall(pending.completion.queue.?.io, wait, .{ self, pending.request.io }) catch |err| {
                if (err == error.Canceled) self.canceled.store(true, .release);
            };
        }

        fn publish(context: *anyopaque, _: *RepositoryOpenRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.published = true;
        }
    };
    var probe = Probe{};
    var scheduler = try @import("ui").WorkerIo.init(testing.allocator, io, .{});
    defer scheduler.deinit();
    var window = WindowQueue.initWithWorkerIo(&scheduler);
    const cli = try Git.init(testing.allocator, .{ .io = io });
    defer cli.deinit();
    var model = Model.init(testing.allocator);
    defer model.deinit();
    {
        const request = try RepositoryOpenRequest.create(cli, "pending-repository");
        errdefer request.destroy();
        const pending = try std.heap.page_allocator.create(Model.PendingRepositoryOpen);
        errdefer std.heap.page_allocator.destroy(pending);
        pending.* = .{
            .owner = &model,
            .request = request,
            .listener = .{ .context = &probe, .publish = Probe.publish },
            .completion = .{ .queue = &window, .context = pending, .run = Model.PendingRepositoryOpen.complete, .progress = true },
        };
        try model.pending_repository_openings.append(testing.allocator, pending);
        errdefer _ = model.pending_repository_openings.pop();
        pending.future = try window.io.concurrent(Probe.run, .{ &probe, pending });
    }
    const deadline = time.milliTimestamp(std.testing.io) + 2000;
    while (!probe.started.load(.acquire) and time.milliTimestamp(std.testing.io) < deadline) {
        _ = window.dispatch(time.milliTimestamp(std.testing.io));
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(probe.started.load(.acquire));
    model.deinit();
    try testing.expect(probe.canceled.load(.acquire));
    try testing.expect(!probe.published);
    try testing.expect(!window.dispatch(time.milliTimestamp(std.testing.io)));
    try testing.expectEqual(@as(usize, 0), model.pending_repository_openings.items.len);
}
