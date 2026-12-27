// Port of `vscode/extensions/git/src/repository.ts` (terminal SCM subset).
//
// Native repositories own their SCM groups, watchers and Quick Diff providers.
// Like Repository.run, synchronous index operations update model state on
// completion, including errors. The native Git CLI supplies the status and
// history refs directly, without optimistic resource groups.
// The repository also projects `statusbar.ts` commands into the provider's
// `status_bar_commands`; two string generations keep published titles valid
// until the SCM activity controller has consumed the latest command list.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const scm = @import("../../../vs/workbench/contrib/scm/common/scm.zig");
const quick_diff = @import("../../../vs/workbench/contrib/scm/common/quickDiff.zig");
const IDisposable = @import("../../../vs/base/common/lifecycle.zig").IDisposable;
const git_quick_diff = @import("quickDiffProvider.zig");
const git_common = @import("../../../vs/workbench/contrib/git/common/gitService.zig");
const git_browser = @import("../../../vs/workbench/contrib/git/browser/gitService.zig");
const git_mod = @import("./git.zig");
const statusbar_mod = @import("statusbar.zig");
const branch_protection = @import("branchProtection.zig");
const operation_mod = @import("operation.zig");
pub const OperationObserver = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque) void,
};
const history_provider_mod = @import("./historyProvider.zig");
const history_mod = @import("../../../vs/workbench/contrib/scm/common/history.zig");
const configuration = @import("../../../vs/platform/configuration/common/configuration.zig");
const ConfigurationService = @import("../../../vs/workbench/services/configuration/browser/configurationService.zig").ConfigurationService;
const Emitter = @import("../../../vs/base/common/event.zig").Emitter;
const Command = @import("../../../vs/editor/common/languages.zig").Command;
const observableModule = @import("../../../vs/base/common/observableInternal/observables/observableValue.zig");
const observableDebug = @import("../../../vs/base/common/observableInternal/debugName.zig");
const observableDeps = @import("../../../vs/base/common/observableInternal/commonFacade/deps.zig");

pub const Git = git_mod.Git;
pub const GitRepository = git_browser.GitRepository;
pub const GitRepositoryState = git_common.GitRepositoryState;
pub const GitChange = git_common.GitChange;
pub const QuickDiffProvider = quick_diff.QuickDiffProvider;
pub const GitHistoryProvider = history_provider_mod.GitHistoryProvider;
pub const Original = quick_diff.Original;

const dispatch = @import("../../../vs/base/common/windowDispatch.zig");
const files = @import("../../../vs/platform/files/common/files.zig");
const time = @import("../../../vs/base/common/timeCompat.zig");

const ipc = @import("ipc/ipcServer.zig");

pub const Host = struct {
    helpers: ?ipc.Host = null,
    auto_refresh: ?*const fn (*anyopaque) bool = null,
    refresh: ?*const fn (*anyopaque) void = null,
    context: *anyopaque,
    /// Executes the default resource command.
    open_resource: ?*const fn (context: *anyopaque, provider: *Repository, resource: *GitScmResource) anyerror!void = null,
};

// The extension host normally awaits Git subprocesses. Here the window owns
// the repository and its events; a detached reader owns the subprocess work
// and passes the result back to the window, without sharing the live Git cache.
const StatusJob = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    exe: []const u8,
    root: []const u8,
    timeout: std.Io.Timeout,
    max_file_size: usize,
    has_history: bool,
    last_head_name: ?[]const u8,
    completion: dispatch.Task,
    future: std.Io.Future(void) = undefined,
    state: ?GitRepositoryState = null,
    refs: ?[]const git_common.GitRef = null,
    base: ?git_common.GitBranch = null,
    history_error: ?anyerror = null,
    disabled_reason: ?[]const u8 = null,

    fn create(owner: *Repository, git: *const Git, window: *dispatch.Queue) !*StatusJob {
        const job = try std.heap.page_allocator.create(StatusJob);
        errdefer std.heap.page_allocator.destroy(job);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        job.* = .{
            .arena = undefined,
            .io = window.workerIo(),
            .exe = try a.dupe(u8, git.exe),
            .root = try a.dupe(u8, owner.root),
            .timeout = git.timeout,
            .max_file_size = git.max_file_size,
            .has_history = owner.history != null,
            .last_head_name = if (owner.history) |history| if (history.last_head_name) |name| try a.dupe(u8, name) else null else null,
            .completion = .{ .queue = window, .context = owner, .run = Repository.applyStatusJob, .progress = true },
        };
        job.arena = arena;
        return job;
    }

    fn read(job: *StatusJob) !void {
        const a = job.arena.allocator();
        const reader = try Git.init(a, .{ .git_path = job.exe, .io = job.io });
        defer reader.deinit();
        defer job.disabled_reason = reader.disabledReason();
        reader.timeout = job.timeout;
        reader.max_file_size = job.max_file_size;
        job.state = try reader.status(job.root);
        if (!job.has_history) return;
        job.readHistory(reader) catch |err| {
            job.history_error = err;
        };
    }

    fn readHistory(job: *StatusJob, reader: *Git) !void {
        const head = job.state.?.head orelse {
            job.refs = &.{};
            return;
        };
        const a = job.arena.allocator();
        const refs = try reader.getRefs(a, job.root, .{}, git_common.CancellationToken.None);
        if (head.ref.name) |name| {
            if (job.last_head_name == null or !std.mem.eql(u8, job.last_head_name.?, name)) {
                job.base = try reader.getBranchBase(a, job.root, name);
            }
        }
        job.refs = refs;
    }

    fn run(job: *StatusJob) void {
        defer job.completion.post();
        dispatch.workerCall(job.completion.queue.?.io, read, .{job}) catch {};
    }

    fn destroy(job: *StatusJob) void {
        job.arena.deinit();
        std.heap.page_allocator.destroy(job);
    }
};

/// A blocking Git request executed by an operation fiber. Process I/O suspends
/// the fiber on the window WorkerIo; the backing worker performs the syscalls.
pub const OperationRequest = union(enum) {
    merge: []const u8,
    merge_abort,
    rebase: Git.RebaseOptions,
    rebase_abort,
    rebase_continue,
    checkout: struct {
        treeish: []const u8,
        options: git_mod.Git.CheckoutOptions,
        pull_before_checkout: bool,
    },
    checkout_remote: struct { remote_ref: []const u8 },
    checkout_detached: struct { treeish: []const u8 },
    create_branch: struct { name: []const u8, ref: ?[]const u8, checkout: bool = true },
    stash: struct { include_untracked: bool, staged: bool = false, message: ?[]const u8 = null },
    stash_apply: ?usize,
    stash_pop: ?usize,
    stash_drop: ?usize,
    discard_working_changes,
    commit: struct {
        message: []const u8,
        files: []const []const u8,
        options: git_common.GitCommitOptions,
    },
    remote: struct { action: git_mod.Git.RemoteAction, remote_name: ?[]const u8 },
    sync_check: struct { fetch_on_pull: bool, ignore_rebase_warning: bool },
    sync_transfer: struct {
        rebase: bool,
        tags: bool,
        auto_stash: bool,
        follow_tags: bool,
        /// Conflicting tags to force-fetch before retrying the pull.
        force_tags: []const []const u8 = &.{},
    },
};

/// Called on the window thread exactly once unless the repository is disposed
/// first, in which case `dispose` runs instead (`complete` is never called).
pub const OperationHandler = struct {
    context: *anyopaque,
    complete: *const fn (context: *anyopaque, result: anyerror!void) void,
    /// Optional result path for `error.TagConflict` carrying the raw Git
    /// stderr that names the rejected tags. Runs before `complete`.
    complete_tag_conflict: ?*const fn (context: *anyopaque, stderr: []const u8) void = null,
    dispose: *const fn (context: *anyopaque) void,
};

fn cloneOperation(arena: Allocator, operation: operation_mod.Operation) !operation_mod.Operation {
    var copy = operation;
    if (operation.ref_label) |label| copy.ref_label = try arena.dupe(u8, label);
    return copy;
}

fn cloneRequest(arena: Allocator, request: OperationRequest) !OperationRequest {
    return switch (request) {
        .merge => |ref| .{ .merge = try arena.dupe(u8, ref) },
        .rebase => |options| .{ .rebase = .{
            .branch = try arena.dupe(u8, options.branch),
            .onto = if (options.onto) |onto| try arena.dupe(u8, onto) else null,
            .rebase_merges = options.rebase_merges,
        } },
        .merge_abort, .rebase_abort, .rebase_continue => request,
        .checkout => |value| .{ .checkout = .{
            .treeish = try arena.dupe(u8, value.treeish),
            .options = value.options,
            .pull_before_checkout = value.pull_before_checkout,
        } },
        .checkout_remote => |value| .{ .checkout_remote = .{ .remote_ref = try arena.dupe(u8, value.remote_ref) } },
        .checkout_detached => |value| .{ .checkout_detached = .{ .treeish = try arena.dupe(u8, value.treeish) } },
        .create_branch => |value| .{ .create_branch = .{
            .name = try arena.dupe(u8, value.name),
            .checkout = value.checkout,
            .ref = if (value.ref) |ref| try arena.dupe(u8, ref) else null,
        } },
        .stash => |value| .{ .stash = .{
            .include_untracked = value.include_untracked,
            .staged = value.staged,
            .message = if (value.message) |message| try arena.dupe(u8, message) else null,
        } },
        .stash_apply, .stash_pop, .stash_drop => request,
        .discard_working_changes => .discard_working_changes,
        .commit => |value| blk: {
            const cloned_files = try arena.alloc([]const u8, value.files.len);
            for (value.files, 0..) |file, index| cloned_files[index] = try arena.dupe(u8, file);
            break :blk .{ .commit = .{
                .message = try arena.dupe(u8, value.message),
                .files = cloned_files,
                .options = value.options,
            } };
        },
        .remote => |value| .{ .remote = .{
            .action = value.action,
            .remote_name = if (value.remote_name) |name| try arena.dupe(u8, name) else null,
        } },
        .sync_check => |value| .{ .sync_check = value },
        .sync_transfer => |value| blk: {
            const force_tags = try arena.alloc([]const u8, value.force_tags.len);
            for (value.force_tags, 0..) |tag, index| force_tags[index] = try arena.dupe(u8, tag);
            break :blk .{ .sync_transfer = .{
                .rebase = value.rebase,
                .tags = value.tags,
                .auto_stash = value.auto_stash,
                .follow_tags = value.follow_tags,
                .force_tags = force_tags,
            } };
        },
    };
}

const QueuedOperation = struct {
    arena: std.heap.ArenaAllocator,
    operation: operation_mod.Operation,
    request: OperationRequest,
    handler: OperationHandler,

    fn create(allocator: Allocator, operation: operation_mod.Operation, request: OperationRequest, handler: OperationHandler) !*QueuedOperation {
        const self = try allocator.create(QueuedOperation);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .operation = operation,
            .request = request,
            .handler = handler,
        };
        errdefer {
            self.arena.deinit();
            allocator.destroy(self);
        }
        const arena = self.arena.allocator();
        self.operation = try cloneOperation(arena, operation);
        self.request = try cloneRequest(arena, request);
        return self;
    }

    fn destroy(self: *QueuedOperation, allocator: Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// One running request. The fiber runs on the window thread but suspends on
/// WorkerIo I/O; status bars, events and user completions are only touched from
/// `Repository.applyOperationJob` after the fiber posted its completion.
const OperationJob = struct {
    owner: *Repository,
    queued: *QueuedOperation,
    /// The window WorkerIo. The operation fiber awaits process I/O through it,
    /// so `future.cancel` interrupts `std.process.run` and its deferred
    /// `child.kill` terminates the Git process.
    io: std.Io,
    exe: []const u8,
    /// Blocking operations wait unbounded, matching upstream `Git.exec` in
    /// `vscode/extensions/git/src/git.ts`: it awaits the child's exit and pipe
    /// close and races only a cancellation token, without a command deadline.
    /// Network transfers and hooks are silent for long periods (Git suppresses
    /// progress when stderr is a pipe), so a read deadline would abort normal
    /// pulls and pushes. `ProcessCancellation` (`git.cancelOperation`) and
    /// `Repository.destroy` kill the child and unblock the fiber; read-only
    /// probes such as `StatusJob` keep `Git.timeout` because they run on the
    /// window thread.
    timeout: std.Io.Timeout,
    max_file_size: usize,
    completion: dispatch.Task,
    future: std.Io.Future(void) = undefined,
    result: ?anyerror = null,
    /// Raw stderr for a `sync_transfer` pull tag conflict, owned by
    /// `std.heap.page_allocator`.
    tag_conflict_stderr: ?[]u8 = null,
    canceled: bool = false,
    cancellation: git_mod.ProcessCancellation = .{},

    helper: ?*ipc.Server = null,

    fn create(owner: *Repository, queued: *QueuedOperation, window: *dispatch.Queue) !*OperationJob {
        const git = owner.git orelse return error.NoGit;
        const job = try std.heap.page_allocator.create(OperationJob);
        job.* = .{
            .owner = owner,
            .queued = queued,
            .io = window.io,
            .exe = git.exe,
            .timeout = .none,
            .max_file_size = git.max_file_size,
            .completion = .{ .queue = window, .context = owner, .run = Repository.applyOperationJob, .progress = true },
        };
        return job;
    }

    fn run(job: *OperationJob) void {
        defer job.completion.post();
        var arena = std.heap.ArenaAllocator.init(job.owner.allocator);
        defer arena.deinit();
        var git = git_mod.Git.init(arena.allocator(), .{
            .git_path = job.exe,
            .io = job.io,
            .cancellation = &job.cancellation,
        }) catch |err| {
            job.result = err;
            return;
        };
        defer git.deinit();
        git.timeout = job.timeout;
        git.max_file_size = job.max_file_size;
        if (job.helper) |helper| git.environ_map = &helper.env;
        runRequest(job, git) catch |err| {
            job.result = err;
        };
    }

    fn runRequest(job: *OperationJob, git: *Git) anyerror!void {
        const root = job.owner.root;
        const request = job.queued.request;
        switch (request) {
            .merge => |ref| try git.merge(root, ref),
            .merge_abort => try git.mergeAbort(root),
            .rebase => |options| try git.rebase(root, options),
            .rebase_abort => try git.rebaseAbort(root),
            .rebase_continue => try git.rebaseContinue(root, (job.owner.host.helpers orelse return error.WindowUnavailable).map),
            .checkout => |value| {
                if (value.pull_before_checkout and !value.options.detached) {
                    fastForwardBranchWorker(git, job.owner.allocator, root, value.treeish) catch {};
                }
                try git.checkout(root, value.treeish, value.options);
            },
            .checkout_remote => |value| {
                if (try git.findTrackingBranch(job.owner.allocator, root, value.remote_ref)) |branch| {
                    defer job.owner.allocator.free(branch);
                    try git.checkout(root, branch, .{});
                } else {
                    try git.checkout(root, value.remote_ref, .{ .track = true });
                }
            },
            .checkout_detached => |value| try git.checkout(root, value.treeish, .{ .detached = true }),
            .create_branch => |value| try git.createBranch(root, value.name, value.checkout, value.ref),
            .stash => |value| try git.createStash(root, value.message, value.include_untracked, value.staged),
            .stash_apply => |index| try git.applyStash(root, index),
            .stash_pop => |index| try git.popStash(root, index),
            .stash_drop => |index| try git.dropStash(root, index),
            .discard_working_changes => try discardWorkingChanges(git, job.io, job.owner.allocator, root),
            .commit => |value| {
                if (job.queued.operation.kind == .rebase_continue) {
                    if (value.files.len > 0) try git.runResourceAction(root, .stage, value.files);
                    try git.rebaseContinue(root, (job.owner.host.helpers orelse return error.WindowUnavailable).map);
                } else try git.commitFiles(root, value.files, value.message, value.options);
            },
            .remote => |value| try git.runRemoteAction(root, value.action, value.remote_name),
            .sync_check => |value| {
                if (value.fetch_on_pull) try git.runRemoteAction(root, .fetch, null);
                if (value.ignore_rebase_warning) return;
                var state = try git.status(root);
                defer state.deinit(git.allocator);
                const head = state.head orelse return;
                const branch = head.ref.name orelse return;
                if (head.upstream == null) return;
                if (try git.maybeRebased(job.owner.allocator, root, branch)) return error.MaybeRebased;
            },
            .sync_transfer => |value| try syncTransferWorker(job, git, root, value),
        }
    }
};

fn fastForwardBranchWorker(git: *Git, allocator: Allocator, root: []const u8, name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const branch = (try git.getBranch(a, root, name)) orelse return;
    const upstream = branch.upstream orelse return;
    const branch_name = branch.ref.name orelse return;
    const refspec = try std.fmt.allocPrint(a, "{s}:{s}", .{ upstream.name, branch_name });
    git.fetchRef(root, upstream.remote, refspec) catch |err| switch (err) {
        error.BranchFastForwardRejected => return,
        else => return err,
    };
}

fn syncTransferWorker(job: *OperationJob, git: *Git, root: []const u8, options: anytype) !void {
    var state = try git.status(root);
    defer state.deinit(git.allocator);
    const head = state.head orelse return;
    const upstream = head.upstream orelse {
        try git.runRemoteAction(root, .push, null);
        return;
    };
    var read_only = false;
    for (state.remotes) |remote_entry| {
        if (std.mem.eql(u8, remote_entry.name, upstream.remote)) read_only = remote_entry.is_read_only;
    }
    if (options.force_tags.len > 0) try git.fetchTags(root, upstream.remote, options.force_tags, true);
    switch (try git.pullOutcome(root, .{
        .remote = upstream.remote,
        .branch = upstream.name,
        .rebase = options.rebase,
        .tags = options.tags,
        .auto_stash = options.auto_stash,
    })) {
        .success => {},
        .tag_conflict => |stderr| {
            const owned = try std.heap.page_allocator.dupe(u8, stderr);
            job.tag_conflict_stderr = owned;
            git.allocator.free(stderr);
            return error.TagConflict;
        },
    }
    if (read_only) return;
    var after = try git.status(root);
    defer after.deinit(git.allocator);
    const ahead = if (after.head) |value| value.ahead else null;
    if (ahead != null and ahead.? == 0) return;
    const branch = head.ref.name orelse return;
    const refspec = try std.fmt.allocPrint(git.allocator, "{s}:{s}", .{ branch, upstream.name });
    defer git.allocator.free(refspec);
    try git.push(root, .{
        .remote = upstream.remote,
        .refspec = refspec,
        .follow_tags = options.follow_tags,
    });
}

fn discardWorkingChanges(git: *Git, io: std.Io, allocator: Allocator, root: []const u8) !void {
    var state = try git.status(root);
    defer state.deinit(git.allocator);
    var restore_paths: std.ArrayList([]const u8) = .empty;
    defer restore_paths.deinit(allocator);
    for (state.working_tree_changes) |change| {
        if (change.path.len == 0) continue;
        try restore_paths.append(allocator, change.path);
        if (change.original_path) |original| try restore_paths.append(allocator, original);
    }
    if (restore_paths.items.len > 0) try git.runResourceAction(root, .restore, restore_paths.items);
    for (state.untracked_changes) |change| {
        if (change.path.len == 0) continue;
        const absolute = try std.fs.path.join(allocator, &.{ root, change.path });
        defer allocator.free(absolute);
        const stat = std.Io.Dir.cwd().statFile(io, absolute, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind == .directory) {
            try std.Io.Dir.cwd().deleteTree(io, absolute);
        } else {
            try std.Io.Dir.cwd().deleteFile(io, absolute);
        }
    }
}

pub const ResourceKind = enum { merge, index, working, untracked };

pub const GitScmResource = struct {
    provider: *Repository,
    relative_path: []u8,
    original_path: ?[]u8 = null,
    absolute_path: []u8,
    kind: ResourceKind,
    /// Porcelain v2 status letter (`M`, `A`, `D`, `R`, `?`, ...).
    status: u8,
    submodule: bool = false,
    conflict: ?[2]u8 = null,
    /// Upstream `Resource.letter` projection (`U` for untracked, `!` for a
    /// conflict, ...); the resource row paints it as a file decoration badge.
    letter: [1]u8,
    decorations: scm.ISCMResourceDecorations,
    iface: scm.ISCMResource,

    /// ResourceCommandResolver.resolveDefaultCommand reads the repository's
    /// effective setting. Explicit Open Change always compares revisions.
    pub fn resolveDefaultCommand(self: *const GitScmResource) scm.ResourceAction {
        const config = self.provider.configuration_service orelse return .open_change;
        const value = config.getValue("git.openDiffOnClick", .{ .resource = self.provider.root }) orelse return .open_change;
        return if (value.* == .bool and !value.bool) .open_file else .open_change;
    }

    /// Upstream ResourceCommandResolver.getLeftResource/getRightResource:
    /// a deleted-by-one-side conflict compares the common base to the
    /// surviving side. Other merge statuses open the working resource.
    pub fn mergeComparison(self: *const GitScmResource) ?struct { left: []const u8, right: []const u8, title: []const u8 } {
        if (self.kind != .merge) return null;
        const xy = self.conflict orelse return null;
        if (xy[0] == 'D' and xy[1] == 'U') return .{ .left = "~1", .right = "~3", .title = "Theirs" };
        if (xy[0] == 'U' and xy[1] == 'D') return .{ .left = "~1", .right = "~2", .title = "Ours" };
        return null;
    }

    pub fn destroy(self: *GitScmResource) void {
        const allocator = self.provider.allocator;
        allocator.free(self.relative_path);
        if (self.original_path) |path| allocator.free(path);
        allocator.free(self.absolute_path);
        if (self.iface.multi_diff_original_uri) |value| allocator.free(value);
        if (self.iface.multi_diff_modified_uri) |value| allocator.free(value);
        if (self.decorations.tooltip) |tooltip| allocator.free(tooltip);
        allocator.destroy(self);
    }
};

pub const GitScmGroup = struct {
    provider: *Repository,
    index: usize,
    id: []const u8,
    label: []const u8,
    hide_when_empty: bool,
    resources: std.ArrayList(*GitScmResource),
    interfaces: std.ArrayList(scm.ISCMResource),
    iface: scm.ISCMResourceGroup,
    resources_changed: Emitter(void),
    changed: Emitter(void),

    pub fn destroy(self: *GitScmGroup) void {
        const allocator = self.provider.allocator;
        for (self.resources.items) |resource| resource.destroy();
        self.resources.deinit(allocator);
        self.interfaces.deinit(allocator);
    }
};

pub const Repository = struct {
    allocator: Allocator,
    /// Null in focused tests that only validate group/resource projection.
    git: ?*Git,
    repository: *GitRepository,
    root: []u8,
    id: []u8,
    label: []u8,
    name: []u8,
    branch: ?[]u8 = null,
    status_bar: statusbar_mod.StatusBarCommands = .{},
    /// `git.branchProtection` matcher for the default provider.
    branch_protection: branch_protection.Protection,
    /// Two generations of status-bar strings keep already-published titles and
    /// tooltips valid until the UI has consumed the newest command list.
    status_bar_arenas: [2]std.heap.ArenaAllocator,
    status_bar_generation: usize = 0,
    operations: operation_mod.OperationManager,
    operation_queue: std.ArrayList(*QueuedOperation),
    operation_job: ?*OperationJob = null,
    operation_completion_idle: std.Io.Event = .is_set,
    operation_observer: ?OperationObserver = null,
    host: Host,
    groups: [4]GitScmGroup,
    group_pointers: [4]*scm.ISCMResourceGroup,
    group_slice: [4]*scm.ISCMResourceGroup,
    base: scm.ISCMProvider,
    source_control: ?*scm.ISCMRepository = null,
    quick_registrations: [2]IDisposable = @splat(.none),
    input: ?scm.ISCMInput = null,
    count_observable: *observableModule.ObservableValue(?usize, void),
    active_repository_name_observable: *observableModule.ObservableValue(?[]const u8, void),
    context_value_observable: *observableModule.ObservableValue(?[]const u8, void),
    action_button: @import("actionButton.zig").ActionButton,
    status_bar_commands_observable: *observableModule.ObservableValue([]const Command, void),
    history_provider_observable: *observableModule.ObservableValue(?*history_mod.ISCMHistoryProvider, void),
    on_resources: Emitter(void),
    on_change: Emitter(void),
    on_did_run_git_status: Emitter(void),
    on_did_run_operation: Emitter(operation_mod.OperationResult),
    on_did_change_input: Emitter(void),
    input_subscription: ?@import("../../../vs/base/common/event.zig").SignalSubscription = null,
    on_did_change_original_resource: Emitter(std.Uri),
    input_placeholder_buffer: [160]u8 = undefined,
    configuration_service: ?*ConfigurationService = null,
    configuration_listener: ?usize = null,
    on_groups: Emitter(void),
    primary_quick_diff: git_quick_diff.GitQuickDiffProvider,
    secondary_quick_diff: git_quick_diff.StagedResourceQuickDiffProvider,
    history: ?*GitHistoryProvider = null,
    file_service: ?files.IFileService = null,
    file_listener: ?usize = null,
    root_watcher: ?files.FileWatch = null,
    dot_git_watcher: ?files.FileWatch = null,
    upstream_watcher: ?files.FileWatch = null,
    dot_git: ?Git.DotGit = null,
    operation_window: ?*dispatch.Queue = null,
    status_timer: dispatch.Task = .{},
    status_job: ?*StatusJob = null,
    refresh_after_status: bool = false,
    next_status_at: i64 = 0,
    focused: bool = true,
    host_focus_listener: ?@import("../../../vs/base/common/event.zig").SignalSubscription = null,
    refresh_when_focused: bool = false,

    pub fn create(
        allocator: Allocator,
        git: ?*Git,
        repository: *GitRepository,
        root: []const u8,
        host: Host,
    ) !*Repository {
        const self = try allocator.create(Repository);
        errdefer allocator.destroy(self);

        const root_copy = try allocator.dupe(u8, root);
        errdefer allocator.free(root_copy);
        const id = try std.fmt.allocPrint(allocator, "git:{s}", .{root});
        errdefer allocator.free(id);
        const label = try allocator.dupe(u8, "Git");
        errdefer allocator.free(label);
        const name = std.fs.path.basename(std.mem.trimEnd(u8, root, "/\\"));
        const name_copy = if (name.len > 0) try allocator.dupe(u8, name) else try allocator.dupe(u8, root);
        errdefer allocator.free(name_copy);
        self.* = .{
            .allocator = allocator,
            .git = git,
            .repository = repository,
            .root = root_copy,
            .id = id,
            .label = label,
            .name = name_copy,
            .branch = null,
            .branch_protection = branch_protection.Protection.init(allocator),
            .status_bar_arenas = .{ std.heap.ArenaAllocator.init(allocator), std.heap.ArenaAllocator.init(allocator) },
            .operations = operation_mod.OperationManager.init(allocator),
            .operation_queue = .empty,
            .host = host,
            .count_observable = undefined,
            .active_repository_name_observable = undefined,
            .context_value_observable = undefined,
            .action_button = undefined,
            .status_bar_commands_observable = undefined,
            .history_provider_observable = undefined,
            .groups = undefined,
            .group_pointers = undefined,
            .group_slice = undefined,
            .base = undefined,
            .on_resources = Emitter(void).init(allocator),
            .on_change = Emitter(void).init(allocator),
            .on_did_run_git_status = Emitter(void).init(allocator),
            .on_did_run_operation = Emitter(operation_mod.OperationResult).init(allocator),
            .on_did_change_input = Emitter(void).init(allocator),
            .on_did_change_original_resource = Emitter(std.Uri).init(allocator),
            .on_groups = Emitter(void).init(allocator),
            .primary_quick_diff = undefined,
            .secondary_quick_diff = undefined,
        };
        errdefer {
            self.on_resources.deinit();
            self.on_change.deinit();
            self.on_did_run_git_status.deinit();
            self.on_did_run_operation.deinit();
            self.on_did_change_input.deinit();
            self.on_did_change_original_resource.deinit();
            self.on_groups.deinit();
            self.branch_protection.deinit();
            for (&self.status_bar_arenas) |*arena| arena.deinit();
            self.operation_queue.deinit(self.allocator);
            self.operations.deinit();
        }

        try self.initProvider();
        errdefer self.deinitProvider();
        if (history_provider_mod.GitHistoryProvider.create(allocator, repository)) |history| {
            errdefer history.destroy();
            if (git) |cli| history.attachGit(cli);
            try history.bindOperations(&self.on_did_run_operation);
            self.history = history;
            self.history_provider_observable.set(history.interface(), null, null);
        } else |_| {}

        return self;
    }

    fn initProvider(self: *Repository) !void {
        const allocator = self.allocator;
        const root = self.root;
        const primary_id = try std.fmt.allocPrint(allocator, "git:{s}:working", .{root});
        errdefer allocator.free(primary_id);
        const secondary_id = try std.fmt.allocPrint(allocator, "git:{s}:staged", .{root});
        errdefer allocator.free(secondary_id);

        self.count_observable = try observableModule.ObservableValue(?usize, void).init(allocator, observableDebug.DebugNameData.init(null, "Git.provider.count", null), null, optionalCountEquals, null);
        errdefer self.count_observable.destroy();
        self.active_repository_name_observable = try observableModule.ObservableValue(?[]const u8, void).init(allocator, observableDebug.DebugNameData.init(null, "Git.provider.activeRepositoryName", null), null, optionalStringEquals, null);
        errdefer self.active_repository_name_observable.destroy();
        self.active_repository_name_observable.dispose_value = disposeOptionalString;
        self.context_value_observable = try observableModule.ObservableValue(?[]const u8, void).init(allocator, observableDebug.DebugNameData.init(null, "Git.provider.contextValue", null), null, optionalStringEquals, null);
        errdefer self.context_value_observable.destroy();
        self.context_value_observable.dispose_value = disposeOptionalString;
        self.action_button = try .init(allocator);
        errdefer self.action_button.value.destroy();
        self.status_bar_commands_observable = try observableModule.ObservableValue([]const Command, void).init(allocator, observableDebug.DebugNameData.init(null, "Git.provider.statusBarCommands", null), &.{}, observableDeps.strictEquals([]const Command), null);
        errdefer self.status_bar_commands_observable.destroy();
        self.history_provider_observable = try observableModule.ObservableValue(?*history_mod.ISCMHistoryProvider, void).init(allocator, observableDebug.DebugNameData.init(null, "Git.provider.historyProvider", null), null, historyProviderEquals, null);
        errdefer self.history_provider_observable.destroy();

        const group_ids = [_][]const u8{ "merge", "index", "working", "untracked" };
        const group_labels = [_][]const u8{ "Merge Changes", "Staged Changes", "Changes", "Untracked Changes" };
        const hide_when_empty = [_]bool{ true, true, false, true };
        for (0..self.groups.len) |index| {
            self.groups[index] = .{
                .provider = self,
                .index = index,
                .id = group_ids[index],
                .label = group_labels[index],
                .hide_when_empty = hide_when_empty[index],
                .resources = .empty,
                .interfaces = .empty,
                .iface = undefined,
                .resources_changed = Emitter(void).init(allocator),
                .changed = Emitter(void).init(allocator),
            };
            self.groups[index].iface = .{
                .context = &self.groups[index],
                .id = group_ids[index],
                .provider = &self.base,
                .label = group_labels[index],
                .hide_when_empty = hide_when_empty[index],
                .multi_diff_editor_enable_view_changes = index != 0,
                .resources_fn = groupResources,
                .on_did_change_resources = &self.groups[index].resources_changed,
                .on_did_change = &self.groups[index].changed,
            };
            self.group_pointers[index] = &self.groups[index].iface;
            self.group_slice[index] = &self.groups[index].iface;
        }

        self.base = .{
            .context = self,
            .id = self.id,
            .provider_id = "git",
            .label = self.label,
            .name = self.name,
            .root_path = self.root,
            .count = self.count_observable.observable(),
            .active_repository_name = self.active_repository_name_observable.observable(),
            .context_value = self.context_value_observable.observable(),
            .action_button = self.action_button.value.observable(),
            .status_bar_commands = self.status_bar_commands_observable.observable(),
            .history_provider = self.history_provider_observable.observable(),
            .groups_fn = providerGroups,
            .refresh_fn = refreshProvider,
            .on_did_change_resource_groups = &self.on_groups,
            .on_did_change_resources = &self.on_resources,
            .on_did_change = &self.on_change,
            .dispose_fn = null,
        };

        self.rebuild();

        self.primary_quick_diff = .init(self, primary_id);
        self.secondary_quick_diff = .init(self, secondary_id);
    }

    pub fn watch(self: *Repository, service: files.IFileService) !void {
        if (self.file_service != null) return;
        const git = self.git orelse return;
        const root_watcher = try service.watch(.{ .scheme = "file", .path = .{ .raw = self.root } }, .{ .recursive = true });
        errdefer root_watcher.dispose();
        try self.listenForFileChanges(service);
        self.root_watcher = root_watcher;
        // A worktree's metadata can live outside its workspace.
        self.dot_git = git.getRepositoryDotGit(self.root) catch return;
        self.dot_git_watcher = service.watch(.{ .scheme = "file", .path = .{ .raw = self.dot_git.?.path } }, .{ .recursive = false }) catch null;
        self.updateUpstreamWatcher();
    }

    // The extension owns its workspace watcher subscription, just as
    // Repository listens to onRepositoryWorkingTreeFileChange and DotGitWatcher.
    fn listenForFileChanges(self: *Repository, service: files.IFileService) !void {
        self.file_listener = try service.on_did_files_change.listen(self, onFileChanges);
        self.file_service = service;
    }

    fn onFileChanges(event: files.FileChangesEvent, self: *Repository) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        for (try event.nativeFileChanges(scratch.allocator())) |change| self.onFileChange(change.resource);
    }

    fn updateUpstreamWatcher(self: *Repository) void {
        const service = self.file_service orelse return;
        const dot = self.dot_git orelse return;
        const head = self.repository.stateRef().head;
        const upstream = if (head) |branch| branch.upstream else null;
        const target = if (upstream) |u| std.fs.path.join(self.allocator, &.{ dot.common_path, "refs", "remotes", u.remote, u.name }) catch return else null;
        defer if (target) |path| self.allocator.free(path);
        if (self.upstream_watcher) |watcher| {
            if (target) |path| if (watcher.matchesFilePath(self.allocator, path)) return;
            watcher.dispose();
            self.upstream_watcher = null;
        }
        if (target) |path| self.upstream_watcher = service.watch(.{ .scheme = "file", .path = .{ .raw = path } }, .{ .recursive = false }) catch null;
    }

    /// The compiled extension performs the createSourceControl and
    /// MainThreadSCM registration steps in process. The input and both
    /// Quick Diff providers have the source control's lifetime.
    pub fn registerSourceControl(self: *Repository, service: scm.ISCMService, quick_service: quick_diff.IQuickDiffService) !void {
        if (self.source_control != null) return error.ProviderAlreadyExists;
        const registered = try service.registerSCMProvider(self.interface());
        self.source_control = registered;
        errdefer self.unregisterSourceControl();
        if (!self.base.is_hidden) {
            for (self.quickDiffProviders(), &self.quick_registrations) |provider, *slot| {
                slot.* = try quick_service.addQuickDiffProvider(provider);
            }
        }
        try self.attachInput(registered.input);
    }

    pub fn unregisterSourceControl(self: *Repository) void {
        self.detachInput();
        const registered = self.source_control orelse return;
        self.source_control = null;
        for (&self.quick_registrations) |*slot| {
            slot.dispose();
            slot.* = .none;
        }
        registered.dispose();
    }

    pub fn attachInput(self: *Repository, input: scm.ISCMInput) !void {
        self.input_subscription = try input.on_did_change.listenDisposable(self, inputChanged);
        self.input = input;
        self.on_did_change_input.fire({}) catch {};
    }

    fn inputChanged(_: void, self: *Repository) !void {
        try self.on_did_change_input.fire({});
    }

    pub fn detachInput(self: *Repository) void {
        if (self.input_subscription) |sub| sub.dispose();
        self.input_subscription = null;
        self.input = null;
    }

    pub fn attachWindow(self: *Repository, window: *dispatch.Queue) void {
        self.operation_window = window;
        self.status_timer = .{ .queue = window, .context = self, .run = updateWhenIdle };
    }

    /// Mirrors upstream `Model`'s per-repository operation listener: the model
    /// aggregates `shouldDisableCommands()` across open repositories into the
    /// `operationInProgress` context key.
    pub fn setOperationObserver(self: *Repository, observer: ?OperationObserver) void {
        self.operation_observer = observer;
    }

    /// Starts a blocking Git request. Only one request runs at a time; later
    /// requests wait in FIFO order, matching the terminal's single Git
    /// delegate. The handler is consumed on success.
    pub fn startOperation(self: *Repository, operation: operation_mod.Operation, request: OperationRequest, handler: OperationHandler) !void {
        if (self.git == null) return error.NoGit;
        if (self.operation_window == null) return error.RepositoryDisposed;
        const continuing = request == .commit and self.repository.stateRef().rebase_in_progress;
        const queued = try QueuedOperation.create(self.allocator, if (continuing) operation_mod.rebase_continue else operation, request, handler);
        if (self.operation_job != null) {
            errdefer queued.destroy(self.allocator);
            try self.operation_queue.append(self.allocator, queued);
            self.updateOperationUi();
            return;
        }
        self.beginOperation(queued) catch |err| {
            queued.destroy(self.allocator);
            return err;
        };
    }

    fn beginOperation(self: *Repository, queued: *QueuedOperation) !void {
        try self.operations.start(queued.operation);
        errdefer self.operations.end(queued.operation);
        const window = self.operation_window orelse return error.WindowUnavailable;
        const job = try OperationJob.create(self, queued, window);
        errdefer std.heap.page_allocator.destroy(job);
        if (self.host.helpers) |host| {
            const askpass = switch (queued.request) {
                .commit, .remote, .sync_check, .sync_transfer, .checkout => if (self.configuration_service) |config| config.getBool("git.useIntegratedAskPass", true) else true,
                else => false,
            };
            const directory = if (queued.request == .commit and queued.request.commit.options.use_editor)
                (self.dot_git orelse return error.NoGit).path
            else
                null;
            if (askpass or directory != null) job.helper = try ipc.Server.start(host, window, askpass, directory);
        }
        errdefer if (job.helper) |helper| helper.destroy();
        job.future = window.io.concurrent(OperationJob.run, .{job}) catch return error.OperationStartFailed;
        self.operation_job = job;
        self.updateOperationUi();
    }

    fn startNextOperation(self: *Repository) void {
        if (self.operation_job != null or self.operation_queue.items.len == 0) return;
        const queued = self.operation_queue.orderedRemove(0);
        self.beginOperation(queued) catch |err| {
            const handler = queued.handler;
            queueHandlerFailure(handler, err);
            queued.destroy(self.allocator);
            self.startNextOperation();
        };
    }

    fn applyOperationJob(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Repository = @ptrCast(@alignCast(context));
        const job = self.operation_job orelse return false;
        const io = job.io;
        self.operation_completion_idle.reset();
        defer self.operation_completion_idle.set(io);
        job.future.await(io);
        if (job.helper) |helper| helper.destroy();
        job.helper = null;
        const result: anyerror!void = if (job.canceled) error.CancellationError else if (job.result) |err| err else {};
        const queued = job.queued;
        // Repository.commitOperationCleanup runs only after Git accepts the commit.
        if (!job.canceled and job.result == null and queued.request == .commit and queued.request.commit.message.len != 0) {
            if (self.input) |input| input.setValue("", false);
        }
        // Repository.run updates the affected repository on success and
        // failure. Publish its result before resolving the command.
        if (!queued.operation.read_only) self.refresh() catch {};
        self.operations.end(queued.operation);
        self.on_did_run_operation.fire(.{
            .operation = queued.operation,
            .failure = if (result) |_| null else |err| err,
        }) catch {};
        if (job.tag_conflict_stderr) |stderr| {
            if (queued.handler.complete_tag_conflict) |complete| {
                complete(queued.handler.context, stderr);
            } else {
                queued.handler.complete(queued.handler.context, result);
            }
        } else {
            queued.handler.complete(queued.handler.context, result);
        }
        self.operation_job = null;
        if (job.tag_conflict_stderr) |stderr| std.heap.page_allocator.free(stderr);
        std.heap.page_allocator.destroy(job);
        queued.destroy(self.allocator);
        self.updateOperationUi();
        if (self.operation_window != null) self.startNextOperation();
        return true;
    }

    fn queueHandlerFailure(handler: OperationHandler, err: anyerror) void {
        handler.complete(handler.context, err);
    }

    /// Upstream cancels the running progress notification; the terminal exposes
    /// this through `git.cancelOperation`.
    pub fn cancelOperation(self: *Repository) bool {
        const job = self.operation_job orelse return false;
        if (!self.operation_completion_idle.isSet()) return false;
        job.canceled = true;
        // Terminate the running child directly. This does not cancel the
        // WorkerIo future, so the window thread never waits on backing I/O.
        job.cancellation.cancel();
        if (job.helper) |helper| helper.cancel();
        return true;
    }

    pub fn isCheckoutRunning(self: *const Repository) bool {
        return self.operations.isRunning(.checkout) or self.operations.isRunning(.checkout_tracking);
    }

    pub fn isCommitRunning(self: *const Repository) bool {
        return self.operations.isRunning(.commit) or self.operations.isRunning(.rebase_continue);
    }

    pub fn isSyncRunning(self: *const Repository) bool {
        return self.operations.isRunning(.sync) or self.operations.isRunning(.push) or self.operations.isRunning(.pull);
    }

    pub fn isOperationIdle(self: *const Repository) bool {
        // A native completion can suspend before the queue advances.
        return self.operation_completion_idle.isSet() and self.operations.isIdle();
    }

    /// Whether a request is running or waiting in the FIFO.
    pub fn hasPendingOperations(self: *const Repository) bool {
        return self.operation_job != null or self.operation_queue.items.len > 0;
    }

    fn activeCheckoutRefLabel(self: *const Repository) ?[]const u8 {
        const job = self.operation_job orelse return null;
        return job.queued.operation.ref_label;
    }

    fn updateActionButton(self: *Repository) void {
        self.action_button.update(.{
            .repository = self.repository.stateRef(),
            .mixed = self.untrackedMode() == .mixed,
            .committing = self.isCommitRunning(),
            .checking_out = self.isCheckoutRunning(),
            .syncing = self.isSyncRunning(),
        });
    }

    fn updateOperationUi(self: *Repository) void {
        self.updateActionButton();
        if (self.operation_observer) |observer| observer.notify(observer.context);
        self.updateStatusBarCommands();
        self.on_change.fire({}) catch {};
    }

    pub fn onFileChange(self: *Repository, path: []const u8) void {
        if (self.configuration_service) |config| if (!config.getBool("git.autorefresh", true)) return;
        if (self.host.auto_refresh) |enabled| if (!enabled(self.host.context)) return;
        const ignore_case = @import("builtin").os.tag == .windows;
        const name = std.fs.path.basename(path);
        if (std.mem.startsWith(u8, name, ".watchman-cookie-")) return;
        const upstream = if (self.upstream_watcher) |w| w.matchesFilePath(self.allocator, path) else false;
        if (!upstream) {
            if (self.dot_git) |dot| {
                if (files.pathEqual(path, dot.path, ignore_case)) return;
                if (files.isParent(path, dot.path, ignore_case)) {
                    if (!files.pathEqual(std.fs.path.dirname(path) orelse return, dot.path, ignore_case) or std.mem.eql(u8, name, "index.lock")) return;
                    self.scheduleStatus();
                    return;
                }
            }
            if (!files.isParent(path, self.root, ignore_case)) return;
            var segments = std.mem.tokenizeAny(u8, path[self.root.len..], "/\\");
            while (segments.next()) |part| if (std.mem.eql(u8, part, ".git")) return;
        }
        self.scheduleStatus();
    }

    fn scheduleStatus(self: *Repository) void {
        if (self.status_job != null) {
            self.refresh_after_status = true;
            return;
        }
        const queue = self.status_timer.queue orelse return;
        self.status_timer.schedule(@max(time.milliTimestamp(queue.io) + 1000, self.next_status_at));
    }

    pub fn attachHostService(self: *Repository, host: @import("../../../vs/workbench/services/host/browser/host.zig").IHostService) !void {
        if (self.host_focus_listener) |listener| listener.dispose();
        self.host_focus_listener = null;
        self.host_focus_listener = try host.on_did_change_focus.listenDisposable(self, onDidChangeWindowState);
        self.onWindowFocus(host.hasFocus());
    }

    fn onDidChangeWindowState(focused: bool, self: *Repository) !void {
        self.onWindowFocus(focused);
    }

    pub fn onWindowFocus(self: *Repository, focused: bool) void {
        self.focused = focused;
        if (focused and self.refresh_when_focused) {
            self.refresh_when_focused = false;
            const queue = self.status_timer.queue orelse return;
            self.status_timer.schedule(@max(time.milliTimestamp(queue.io), self.next_status_at));
        }
    }

    fn updateWhenIdle(ctx: *anyopaque, now: i64, _: bool) bool {
        const self: *Repository = @ptrCast(@alignCast(ctx));
        if (!self.focused) {
            self.refresh_when_focused = true;
            return false;
        }
        if (self.git) |git| {
            if (git.isDisabled()) return false;
            if (self.status_job != null) {
                self.refresh_after_status = true;
                return false;
            }
            const window = self.status_timer.queue orelse return false;
            const job = StatusJob.create(self, git, window) catch return false;
            job.future = window.io.concurrent(StatusJob.run, .{job}) catch {
                job.destroy();
                return false;
            };
            self.status_job = job;
            return false;
        }
        // A delegate-only repository is used by focused status timing tests.
        if (self.host.refresh) |refresh_status| refresh_status(self.host.context);
        self.next_status_at = now + 5000;
        return true;
    }

    fn applyStatusJob(context: *anyopaque, now: i64, _: bool) bool {
        const self: *Repository = @ptrCast(@alignCast(context));
        const job = self.status_job.?;
        job.future.await(job.completion.queue.?.io);
        self.status_job = null;
        defer job.destroy();
        self.next_status_at = now + 5000;
        if (self.refresh_after_status) {
            self.refresh_after_status = false;
            self.scheduleStatus();
        }

        const git = self.git.?;
        if (job.disabled_reason) |reason| git.markUnavailable(reason);
        if (git.isDisabled()) return false;
        git.invalidate();
        const status_succeeded = if (job.state) |state| blk: {
            self.repository.updateState(state, null) catch break :blk false;
            break :blk true;
        } else false;
        self.publishStatus(status_succeeded);
        // Upstream `Operation.Status` is not read-only (`operation.ts`), so
        // automatic status refreshes update GitHistoryProvider refs and
        // publish a ref-change delta when refs actually change.
        if (self.history) |history| {
            if (job.history_error) |err| history.last_error = err;
            if (status_succeeded) if (job.refs) |refs| {
                _ = history.applyRefs(refs, .{ .captured = job.base }, false) catch |err| blk: {
                    history.last_error = err;
                    break :blk false;
                };
            };
        }
        return true;
    }

    fn cancelStatusJob(self: *Repository) void {
        const job = self.status_job orelse return;
        self.status_job = null;
        self.refresh_after_status = false;
        job.completion.detach();
        job.future.cancel(job.completion.queue.?.io);
        job.destroy();
    }

    fn deinitProvider(self: *Repository) void {
        const allocator = self.allocator;
        self.history_provider_observable.destroy();
        self.status_bar_commands_observable.destroy();
        self.action_button.value.destroy();
        self.context_value_observable.destroy();
        self.active_repository_name_observable.destroy();
        self.count_observable.destroy();
        allocator.free(@constCast(self.primary_quick_diff.base.id));
        allocator.free(@constCast(self.secondary_quick_diff.base.id));
        for (&self.groups) |*group| {
            for (group.resources.items) |resource| resource.destroy();
            group.resources.deinit(self.allocator);
            group.interfaces.deinit(self.allocator);
            group.resources_changed.deinit();
            group.changed.deinit();
        }
    }

    pub fn destroy(self: *Repository) void {
        self.unregisterSourceControl();
        const allocator = self.allocator;
        self.status_timer.detach();
        if (self.operation_window) |window| {
            self.operation_window = null;
            self.operation_completion_idle.waitUncancelable(window.io);
        }
        if (self.operation_job) |job| {
            job.completion.detach();
            job.cancellation.cancel();
            if (job.helper) |helper| helper.cancel();
            job.future.await(job.io);
            if (job.helper) |helper| helper.destroy();
            job.queued.handler.dispose(job.queued.handler.context);
            job.queued.destroy(allocator);
            if (job.tag_conflict_stderr) |stderr| std.heap.page_allocator.free(stderr);
            std.heap.page_allocator.destroy(job);
            self.operation_job = null;
        }
        if (self.host_focus_listener) |listener| listener.dispose();
        self.deinitProvider();
        self.detachConfiguration();
        self.cancelStatusJob();
        if (self.file_listener) |listener| self.file_service.?.on_did_files_change.unlisten(listener);
        if (self.upstream_watcher) |w| w.dispose();
        if (self.dot_git_watcher) |w| w.dispose();
        if (self.root_watcher) |w| w.dispose();
        if (self.dot_git) |dot| dot.deinit(allocator);
        if (self.history) |history| history.destroy();
        self.history = null;
        self.on_resources.deinit();
        self.on_change.deinit();
        self.on_did_run_git_status.deinit();
        self.on_did_run_operation.deinit();
        self.on_did_change_input.deinit();
        self.on_did_change_original_resource.deinit();
        self.on_groups.deinit();
        self.branch_protection.deinit();
        for (&self.status_bar_arenas) |*arena| arena.deinit();
        for (self.operation_queue.items) |queued| {
            queued.handler.dispose(queued.handler.context);
            queued.destroy(self.allocator);
        }
        self.operation_queue.deinit(self.allocator);
        self.operations.deinit();
        if (self.branch) |branch| allocator.free(branch);
        allocator.free(self.root);
        allocator.free(self.id);
        allocator.free(self.label);
        allocator.free(self.name);
        allocator.destroy(self);
    }

    pub fn interface(self: *Repository) *scm.ISCMProvider {
        return &self.base;
    }

    pub fn historyProvider(self: *Repository) ?*GitHistoryProvider {
        return self.history;
    }

    pub fn detachConfiguration(self: *Repository) void {
        if (self.configuration_listener) |listener| self.configuration_service.?.unlistenConfigurationChange(listener);
        self.configuration_listener = null;
        self.configuration_service = null;
    }

    pub fn setConfiguration(self: *Repository, config: ?*ConfigurationService) !void {
        self.detachConfiguration();
        self.configuration_service = config;
        if (config) |service| self.configuration_listener = try service.listenConfigurationChange(self, onDidChangeConfiguration);
        self.applyConfiguration();
        if (self.untrackedMode() != .mixed) self.rebuild();
    }

    pub const UntrackedMode = enum { mixed, separate, hidden };

    pub fn untrackedMode(self: *const Repository) UntrackedMode {
        const config = self.configuration_service orelse return .mixed;
        const value = config.getValue("git.untrackedChanges", .{ .resource = self.root }) orelse return .mixed;
        return if (value.* == .string) std.meta.stringToEnum(UntrackedMode, value.string) orelse .mixed else .mixed;
    }

    fn onDidChangeConfiguration(change: configuration.Change, self: *Repository) !void {
        if (configuration.affectsConfiguration(change, "git.untrackedChanges")) self.publishStatus(false);
        if (configuration.affectsConfiguration(change, "git.showActionButton") or
            configuration.affectsConfiguration(change, "git.enableSmartCommit") or
            configuration.affectsConfiguration(change, "git.suggestSmartCommit") or
            configuration.affectsConfiguration(change, "git.smartCommitChanges") or
            configuration.affectsConfiguration(change, "git.showCommitInput") or
            configuration.affectsConfiguration(change, "git.commitShortHashLength") or
            configuration.affectsConfiguration(change, "git.branchSortOrder") or
            configuration.affectsConfiguration(change, "git.enableStatusBarSync") or
            configuration.affectsConfiguration(change, "git.branchProtection"))
            self.applyConfiguration();
    }

    fn applyConfiguration(self: *Repository) void {
        const config = self.configuration_service;
        self.action_button.configure(config, self.root);
        self.updateActionButton();
        self.base.input_box_visible = if (config) |service| service.getBool("git.showCommitInput", true) else true;
        var short_hash_length: usize = 7;
        if (config) |service| {
            if (service.getValue("git.commitShortHashLength", .{})) |value| {
                if (value.* == .integer) short_hash_length = @intCast(@max(value.integer, 1));
            }
        }
        self.setCommitShortHashLength(short_hash_length);
        if (self.history) |history| {
            history.branch_sort_order = .committerdate;
            if (config) |service| {
                if (service.getValue("git.branchSortOrder", .{})) |value| {
                    if (value.* != .string or !std.mem.eql(u8, value.string, "committerdate"))
                        history.branch_sort_order = .alphabetically;
                }
            }
        }
        self.status_bar.setEnabled(if (config) |service| service.getBool("git.enableStatusBarSync", true) else true);
        var protected_branches: std.ArrayList([]const u8) = .empty;
        defer protected_branches.deinit(self.allocator);
        if (config) |service| {
            if (service.getValue("git.branchProtection", .{})) |value| {
                if (value.* == .array) for (value.array.items) |item| {
                    if (item != .string) continue;
                    const branch_pattern = std.mem.trim(u8, item.string, " \t\r\n");
                    if (branch_pattern.len == 0) continue;
                    protected_branches.append(self.allocator, branch_pattern) catch continue;
                };
            }
        }
        self.branch_protection.update(protected_branches.items) catch {};
        self.updateStatusBarCommands();
        self.on_change.fire({}) catch {};
    }

    pub fn setCommitShortHashLength(self: *Repository, length: usize) void {
        if (self.history) |history| history.setCommitShortHashLength(length);
    }

    /// Re-reads history refs; returns whether anything changed. Errors are kept
    /// on the provider (`lastError`) so the view can show an empty state.
    pub fn refreshHistoryRefs(self: *Repository, silent: bool) bool {
        const history = self.history orelse return false;
        return history.refreshRefs(silent) catch |err| {
            history.last_error = err;
            return false;
        };
    }

    pub fn quickDiffProviders(self: *Repository) [2]*QuickDiffProvider {
        return .{ self.primary_quick_diff.interface(), self.secondary_quick_diff.interface() };
    }

    /// The Git resource's status determines its original and modified
    /// resources. Deletion conflicts use mergeComparison; the remaining
    /// merge statuses open the working file.
    pub fn diffRefsForResource(self: *Repository, resource: *const GitScmResource) ?struct { left: git_mod.DiffRef, right: git_mod.DiffRef } {
        _ = self;
        return switch (resource.kind) {
            .merge => null,
            .untracked => .{ .left = .empty, .right = .working },
            .index => .{ .left = .head, .right = .index },
            // The working-tree modified resource has the stable Git URI
            // with ref "~" (the index when staged, otherwise HEAD). The
            // index contains HEAD's blob when the file is not staged, so it
            // is also the correct initial content for that same resource.
            .working => .{ .left = if (resource.status == 'M') .index else .head, .right = .working },
        };
    }

    pub fn stage(self: *Repository, path: []const u8, contents: []const u8, encoding: @import("../../../vs/workbench/services/textfile/common/encoding.zig").Encoding) !void {
        const codec = @import("../../../vs/workbench/services/textfile/common/encoding.zig");
        const relative = self.relativePath(path) orelse return error.OutsideRepository;
        const bytes = try codec.encode(self.allocator, contents, encoding);
        defer self.allocator.free(bytes);
        const git = self.git orelse return error.NoGit;
        defer self.updateModelState();
        try git.stage(self.root, relative, bytes);
        self.notifyOriginalResourceChanged(path);
    }

    fn notifyOriginalResourceChanged(self: *Repository, path: []const u8) void {
        self.on_did_change_original_resource.fire(.{ .scheme = "file", .path = .{ .raw = path } }) catch {};
    }

    // Upstream Repository.revert invalidates the specific original resources
    // as soon as the index operation completes, before the debounced status.
    pub fn runResourceAction(self: *Repository, operation: Git.ResourceAction, paths: []const []const u8) !void {
        const git = self.git orelse return error.NoGit;
        defer self.updateModelState();
        try git.runResourceAction(self.root, operation, paths);
        if (operation != .unstage and operation != .unstage_unborn) return;
        for (paths) |relative| {
            const absolute = std.fs.path.join(self.allocator, &.{ self.root, relative }) catch continue;
            defer self.allocator.free(absolute);
            self.notifyOriginalResourceChanged(absolute);
        }
    }

    pub fn isSubmoduleResource(self: *const Repository, path: []const u8) bool {
        for (self.repository.stateRef().submodules) |module| {
            const absolute = std.fs.path.join(self.allocator, &.{ self.root, module.path }) catch continue;
            defer self.allocator.free(absolute);
            if (@import("util.zig").pathEquals(self.allocator, absolute, path) catch false) return true;
        }
        return false;
    }

    /// Upstream Model.getOpenRepository excludes a parent's submodule tree
    /// even when the submodule has no current status entry.
    pub fn containsSubmodule(self: *const Repository, path: []const u8) bool {
        const util = @import("util.zig");
        const state = self.repository.stateRef();
        for (state.submodules) |module| {
            const absolute = std.fs.path.join(self.allocator, &.{ self.root, module.path }) catch continue;
            defer self.allocator.free(absolute);
            if ((util.pathEquals(self.allocator, absolute, path) catch false) or (util.isDescendant(self.allocator, absolute, path) catch false)) return true;
        }
        // Porcelain can identify a Gitlink before its .gitmodules entry is
        // written (including a freshly staged submodule).
        for ([_][]const GitChange{ state.index_changes, state.working_tree_changes, state.merge_changes }) |changes| {
            for (changes) |change| {
                if (!change.submodule) continue;
                const absolute = std.fs.path.join(self.allocator, &.{ self.root, change.path }) catch continue;
                defer self.allocator.free(absolute);
                if ((util.pathEquals(self.allocator, absolute, path) catch false) or (util.isDescendant(self.allocator, absolute, path) catch false)) return true;
            }
        }
        return false;
    }

    pub fn count(self: *const Repository) usize {
        var total: usize = 0;
        for (&self.groups) |*group| total += group.resources.items.len;
        return total;
    }

    /// Recomputes the status and rebuilds the group resource lists.
    fn refreshProvider(context: *anyopaque) void {
        const self: *Repository = @ptrCast(@alignCast(context));
        self.updateModelState();
    }

    /// CommandCenter.refresh targets the selected repository. Publish even
    /// an empty ref delta so a scrolled Graph can leave the outdated state.
    pub fn runRefresh(self: *Repository) !void {
        const operation = operation_mod.refresh;
        try self.operations.start(operation);
        self.updateOperationUi();
        defer self.updateOperationUi();
        const result = self.refresh();
        self.operations.end(operation);
        self.on_did_run_operation.fire(.{
            .operation = operation,
            .failure = if (result) |_| null else |err| err,
        }) catch {};
        return result;
    }

    pub fn updateModelState(self: *Repository) void {
        self.refresh() catch {};
        _ = self.refreshHistoryRefs(true);
    }

    pub fn refresh(self: *Repository) !void {
        self.cancelStatusJob();
        var status_succeeded = false;
        if (self.git) |git| {
            if (git.refresh(self.repository)) |_| {
                status_succeeded = true;
            } else |_| {}
        }
        self.publishStatus(status_succeeded);
    }

    pub fn acceptState(self: *Repository) void {
        self.on_change.fire({}) catch {};
        self.on_did_run_git_status.fire({}) catch {};
    }

    fn publishStatus(self: *Repository, status_succeeded: bool) void {
        self.rebuild();
        self.updateUpstreamWatcher();
        for (&self.groups) |*group| {
            group.resources_changed.fire({}) catch {};
            group.changed.fire({}) catch {};
        }
        self.on_resources.fire({}) catch {};
        self.on_change.fire({}) catch {};
        if (status_succeeded) self.on_did_run_git_status.fire({}) catch {};
    }

    fn rebuild(self: *Repository) void {
        for (&self.groups) |*group| {
            for (group.resources.items) |resource| resource.destroy();
            group.resources.clearRetainingCapacity();
            group.interfaces.clearRetainingCapacity();
        }

        const state = self.repository.stateRef();
        for (state.merge_changes) |change| {
            self.appendResource(0, .merge, change) catch {};
        }
        for (state.index_changes) |change| {
            self.appendResource(1, .index, change) catch {};
        }
        for (state.working_tree_changes) |change| {
            self.appendResource(2, .working, change) catch {};
        }
        const mode = self.untrackedMode();
        if (mode != .hidden) for (state.untracked_changes) |change| {
            self.appendResource(if (mode == .separate) 3 else 2, .untracked, change) catch {};
        };

        for (&self.groups) |*group| {
            for (group.resources.items) |resource| {
                group.interfaces.append(self.allocator, resource.iface) catch {};
            }
        }
        const resource_count = self.count();
        self.count_observable.set(resource_count, null, null);
        self.publishActiveRepositoryName(state);
        self.updateStatusBarCommands();
        if (self.branch) |branch| self.allocator.free(branch);
        self.branch = null;
        if (state.head) |head| {
            if (head.ref.name) |branch_name| {
                self.branch = self.allocator.dupe(u8, branch_name) catch null;
            }
        }
        self.base.detail = self.branch;
        self.updateActionButton();
        self.base.fresh_repository = if (state.head) |head| head.ref.commit == null else true;
        // Upstream leaves `{0}` for SCMInputWidget to replace with the
        // accept-input keybinding label.
        self.base.input_box_placeholder = if (self.branch) |branch|
            std.fmt.bufPrint(&self.input_placeholder_buffer, "Message ({{0}} to commit on \"{s}\")", .{branch}) catch "Message ({0} to commit)"
        else
            "Message ({0} to commit)";
    }

    /// Upstream `Repository.isBranchProtected`.
    pub fn isBranchProtected(self: *const Repository, head: ?git_common.GitBranch) bool {
        const branch = head orelse return false;
        const name = branch.ref.name orelse return false;
        return self.branch_protection.matches(name);
    }

    /// Branch-name form used by the checkout picker's protected item.
    pub fn isBranchNameProtected(self: *const Repository, name: []const u8) bool {
        return self.branch_protection.matches(name);
    }

    /// Rebuilds the provider's status-bar commands. Strings are published from
    /// the next arena generation; a failed update keeps the previous list so
    /// already-rendered entries do not point at freed memory.
    fn updateStatusBarCommands(self: *Repository) void {
        const state = self.repository.stateRef();
        const next = (self.status_bar_generation + 1) % 2;
        const arena = &self.status_bar_arenas[next];
        _ = arena.reset(.retain_capacity);
        const commands = self.status_bar.commands(.{
            .head = state.head,
            .remotes = state.remotes,
            .index_changes = state.index_changes.len,
            .working_tree_changes = state.working_tree_changes.len,
            .untracked_changes = state.untracked_changes.len,
            .merge_in_progress = state.merge_in_progress,
            .rebase_in_progress = state.rebase_in_progress,
            .is_hidden = self.base.is_hidden,
            .is_branch_protected = self.isBranchProtected(state.head),
            .is_checkout_running = self.isCheckoutRunning(),
            .is_commit_running = self.isCommitRunning(),
            .is_sync_running = self.isSyncRunning(),
            .ref_label = self.activeCheckoutRefLabel(),
        }, arena.allocator()) catch return;
        self.status_bar_commands_observable.set(commands, null, null);
        self.status_bar_generation = next;
    }

    fn publishActiveRepositoryName(self: *Repository, state: *const GitRepositoryState) void {
        var value: ?[]const u8 = null;
        if (state.is_worktree) {
            const trimmed = std.mem.trimEnd(u8, self.root, "/\\");
            const base = std.fs.path.basename(trimmed);
            if (base.len > 0) value = self.allocator.dupe(u8, base) catch null;
        }
        const current = self.active_repository_name_observable.get();
        if (optionalStringEquals(current, value)) {
            if (value) |text| self.allocator.free(text);
            return;
        }
        self.active_repository_name_observable.set(value, null, null);
    }

    fn appendResource(self: *Repository, group_index: usize, kind: ResourceKind, change: GitChange) !void {
        const resource = try self.allocator.create(GitScmResource);
        errdefer self.allocator.destroy(resource);
        const relative = try self.allocator.dupe(u8, change.path);
        errdefer self.allocator.free(relative);
        const original = if (change.original_path) |path| try self.allocator.dupe(u8, path) else null;
        errdefer if (original) |path| self.allocator.free(path);
        const absolute = if (change.path.len > 0 and std.fs.path.isAbsolute(change.path))
            try self.allocator.dupe(u8, change.path)
        else
            try std.fs.path.join(self.allocator, &.{ self.root, change.path });
        errdefer self.allocator.free(absolute);
        const status: u8 = if (change.status != 0) change.status else switch (kind) {
            .merge => 'U',
            .untracked => '?',
            else => 'M',
        };
        const info = statusDecoration(kind, status, change.conflict);
        const tooltip = try self.allocator.dupe(u8, info.tooltip);
        errdefer self.allocator.free(tooltip);

        const submodule = change.submodule or self.isSubmoduleResource(absolute);
        const uris = @import("uri.zig");
        const previous_absolute = if (original) |path| try std.fs.path.join(self.allocator, &.{ self.root, path }) else null;
        defer if (previous_absolute) |value| self.allocator.free(value);
        const original_uri = if (submodule) null else switch (kind) {
            .merge => if (change.conflict) |xy|
                if ((xy[0] == 'D' and xy[1] == 'U') or (xy[0] == 'U' and xy[1] == 'D')) try uris.gitUriString(self.allocator, absolute, "~1") else null
            else
                null,
            .untracked => null,
            .index => switch (status) {
                'A', 'C' => null,
                else => try uris.gitUriString(self.allocator, previous_absolute orelse absolute, "HEAD"),
            },
            .working => switch (status) {
                'A', '?' => null,
                'M' => try uris.gitUriString(self.allocator, absolute, "~"),
                else => try uris.gitUriString(self.allocator, previous_absolute orelse absolute, "HEAD"),
            },
        };
        errdefer if (original_uri) |value| self.allocator.free(value);
        // Upstream Repository.getResources represents a submodule change
        // as one virtual patch in the parent repository, not the checked-out
        // directory or a pair of Gitlink object IDs.
        const modified_uri = if (submodule)
            try uris.gitUriStringWithOptions(self.allocator, absolute, if (kind == .index) "index" else "wt", .{ .submodule_of = self.root })
        else if (kind == .merge)
            if (change.conflict) |xy|
                if ((xy[0] == 'U' and xy[1] == 'U') or (xy[0] == 'A' and xy[1] == 'A')) try uris.fileUriString(self.allocator, absolute) else null
            else
                null
        else if (status == 'D') null else switch (kind) {
            .index => try uris.gitUriString(self.allocator, absolute, ""),
            .working, .untracked => try uris.fileUriString(self.allocator, absolute),
            .merge => unreachable,
        };
        errdefer if (modified_uri) |value| self.allocator.free(value);

        const group = &self.groups[group_index];
        resource.* = .{
            .provider = self,
            .relative_path = relative,
            .original_path = original,
            .absolute_path = absolute,
            .kind = kind,
            .status = status,
            .submodule = submodule,
            .conflict = change.conflict,
            .letter = .{info.letter},
            .decorations = .{
                .tooltip = tooltip,
                .strike_through = info.strike_through,
                .faded = false,
                .letter = &resource.letter,
                .color = info.color,
            },
            .iface = .{
                .context = resource,
                .resource_group = &group.iface,
                .source_path = absolute,
                .decorations = .{
                    .tooltip = tooltip,
                    .strike_through = info.strike_through,
                    .faded = false,
                    .letter = &resource.letter,
                    .color = info.color,
                },
                .context_value = if (kind == .untracked or (kind == .working and status == '?')) "untracked" else null,
                .command = null,
                .multi_diff_original_uri = original_uri,
                .multi_diff_modified_uri = modified_uri,
                .open_fn = openResource,
            },
        };
        try group.resources.append(self.allocator, resource);
    }

    fn relativePath(self: *const Repository, path: []const u8) ?[]const u8 {
        const root = std.mem.trimEnd(u8, self.root, "/\\");
        if (path.len <= root.len + 1) return null;
        if (!std.mem.startsWith(u8, path, root)) return null;
        if (path[root.len] != '/' and path[root.len] != '\\') return null;
        return path[root.len + 1 ..];
    }
};

const StatusDecoration = struct {
    letter: u8,
    tooltip: []const u8,
    color: []const u8,
    strike_through: bool = false,
};

/// Port of the upstream `git` extension's `Resource.getStatusLetter`/
/// `getStatusText`/`getStatusColor` mapping. The terminal provider carries the
/// resulting file decoration on the SCM resource because the workbench has no
/// general file decoration service.
fn statusDecoration(kind: ResourceKind, status: u8, conflict: ?[2]u8) StatusDecoration {
    return switch (kind) {
        .merge => conflictDecoration(conflict),
        .index => switch (status) {
            'M' => .{ .letter = 'M', .tooltip = "Index Modified", .color = "gitDecoration.stageModifiedResourceForeground" },
            'A' => .{ .letter = 'A', .tooltip = "Index Added", .color = "gitDecoration.addedResourceForeground" },
            'D' => .{ .letter = 'D', .tooltip = "Index Deleted", .color = "gitDecoration.stageDeletedResourceForeground", .strike_through = true },
            'R' => .{ .letter = 'R', .tooltip = "Index Renamed", .color = "gitDecoration.renamedResourceForeground" },
            'C' => .{ .letter = 'C', .tooltip = "Index Copied", .color = "gitDecoration.renamedResourceForeground" },
            else => .{ .letter = status, .tooltip = "Index Modified", .color = "gitDecoration.stageModifiedResourceForeground" },
        },
        .working => switch (status) {
            'M' => .{ .letter = 'M', .tooltip = "Modified", .color = "gitDecoration.modifiedResourceForeground" },
            'D' => .{ .letter = 'D', .tooltip = "Deleted", .color = "gitDecoration.deletedResourceForeground", .strike_through = true },
            'A' => .{ .letter = 'A', .tooltip = "Intent to Add", .color = "gitDecoration.addedResourceForeground" },
            'R' => .{ .letter = 'R', .tooltip = "Intent to Rename", .color = "gitDecoration.renamedResourceForeground" },
            'T' => .{ .letter = 'T', .tooltip = "Type Changed", .color = "gitDecoration.modifiedResourceForeground" },
            '?' => .{ .letter = 'U', .tooltip = "Untracked", .color = "gitDecoration.untrackedResourceForeground" },
            else => .{ .letter = status, .tooltip = "Modified", .color = "gitDecoration.modifiedResourceForeground" },
        },
        .untracked => .{ .letter = 'U', .tooltip = "Untracked", .color = "gitDecoration.untrackedResourceForeground" },
    };
}

fn conflictDecoration(conflict: ?[2]u8) StatusDecoration {
    const pair = conflict orelse return .{
        .letter = '!',
        .tooltip = "Conflict",
        .color = "gitDecoration.conflictingResourceForeground",
    };
    const xy = pair;
    if (xy[0] == 'D' and xy[1] == 'D') {
        return .{ .letter = '!', .tooltip = "Conflict: Both Deleted", .color = "gitDecoration.conflictingResourceForeground", .strike_through = true };
    }
    if (xy[0] == 'A' and xy[1] == 'U') {
        return .{ .letter = '!', .tooltip = "Conflict: Added By Us", .color = "gitDecoration.conflictingResourceForeground" };
    }
    if (xy[0] == 'U' and xy[1] == 'D') {
        return .{ .letter = '!', .tooltip = "Conflict: Deleted By Them", .color = "gitDecoration.conflictingResourceForeground", .strike_through = true };
    }
    if (xy[0] == 'U' and xy[1] == 'A') {
        return .{ .letter = '!', .tooltip = "Conflict: Added By Them", .color = "gitDecoration.conflictingResourceForeground" };
    }
    if (xy[0] == 'D' and xy[1] == 'U') {
        return .{ .letter = '!', .tooltip = "Conflict: Deleted By Us", .color = "gitDecoration.conflictingResourceForeground", .strike_through = true };
    }
    if (xy[0] == 'A' and xy[1] == 'A') {
        return .{ .letter = '!', .tooltip = "Conflict: Both Added", .color = "gitDecoration.conflictingResourceForeground" };
    }
    if (xy[0] == 'U' and xy[1] == 'U') {
        return .{ .letter = '!', .tooltip = "Conflict: Both Modified", .color = "gitDecoration.conflictingResourceForeground" };
    }
    return .{ .letter = '!', .tooltip = "Conflict", .color = "gitDecoration.conflictingResourceForeground" };
}

fn optionalCountEquals(a: ?usize, b: ?usize) bool {
    return a == b;
}

fn optionalStringEquals(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn historyProviderEquals(a: ?*history_mod.ISCMHistoryProvider, b: ?*history_mod.ISCMHistoryProvider) bool {
    return a == b;
}

fn disposeOptionalString(_: ?*anyopaque, allocator: Allocator, value: ?[]const u8) void {
    if (value) |text| allocator.free(text);
}

fn providerGroups(context: *anyopaque) []const *scm.ISCMResourceGroup {
    const self: *Repository = @ptrCast(@alignCast(context));
    return &self.group_slice;
}

fn groupResources(context: *anyopaque) []const scm.ISCMResource {
    const group: *GitScmGroup = @ptrCast(@alignCast(context));
    return group.interfaces.items;
}

fn openResource(context: *anyopaque, preserve_focus: bool) anyerror!void {
    _ = preserve_focus;
    const resource: *GitScmResource = @ptrCast(@alignCast(context));
    const open = resource.provider.host.open_resource orelse return error.InvalidScmResource;
    return open(
        resource.provider.host.context,
        resource.provider,
        resource,
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The fake repository root is spelled the way the host spells an absolute
/// path, so the provider's `std.fs.path.join` expectations match production.
const test_root = if (builtin.os.tag == .windows) "C:\\repo" else "/repo";

const FakeDelegate = struct {
    base: git_common.IGitExtensionDelegate = undefined,

    fn init(self: *FakeDelegate) void {
        self.base = .{
            .context = self,
            .repositories_fn = repositories,
            .open_repository_fn = openRepository,
            .get_refs_fn = getRefs,
            .diff_between_with_stats_fn = diffBetween,
            .diff_between_with_stats2_fn = diffBetween2,
            .commit_files_fn = commitFiles,
            .log_fn = log,
            .diff_root_commit_fn = diffRootCommit,
            .merge_base_fn = mergeBase,
            .get_branch_fn = getBranch,
            .get_branch_base_fn = getBranchBase,
            .read_ref_at_fn = readRefAt,
            .has_git_version_at_least_fn = hasGitVersionAtLeast,
        };
    }

    fn repositories(_: *anyopaque) []const git_common.IGitRepository {
        return &.{};
    }
    fn openRepository(_: *anyopaque, _: []const u8) anyerror!?git_common.IGitRepository {
        return null;
    }
    fn getRefs(_: *anyopaque, _: Allocator, _: []const u8, _: git_common.GitRefQuery, _: git_common.CancellationToken) anyerror![]git_common.GitRef {
        return &.{};
    }
    fn diffBetween(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8, _: ?[]const u8) anyerror![]git_common.GitDiffChange {
        return &.{};
    }
    fn diffBetween2(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: ?[]const u8) anyerror![]git_common.GitDiffChange {
        return &.{};
    }
    fn commitFiles(_: *anyopaque, _: []const u8, _: []const []const u8, _: []const u8, _: git_common.GitCommitOptions) anyerror!void {}
    fn log(_: *anyopaque, _: Allocator, _: []const u8, _: git_common.GitLogOptions, _: git_common.CancellationToken) anyerror![]git_common.GitCommit {
        return &.{};
    }
    fn diffRootCommit(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8) anyerror![]git_common.GitDiffChange {
        return &.{};
    }
    fn mergeBase(_: *anyopaque, _: Allocator, _: []const u8, _: []const []const u8) anyerror!?[]u8 {
        return null;
    }
    fn getBranch(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8) anyerror!?git_common.GitBranch {
        return null;
    }
    fn getBranchBase(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8) anyerror!?git_common.GitBranch {
        return null;
    }
    fn readRefAt(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8) anyerror!?[]u8 {
        return null;
    }
    fn hasGitVersionAtLeast(_: *anyopaque, _: usize, _: usize) bool {
        return true;
    }
};

const TestHost = struct {
    opened: usize = 0,

    fn openChange(context: *anyopaque, _: *Repository, _: *GitScmResource) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.opened += 1;
    }
};

fn makeState(allocator: Allocator) !GitRepositoryState {
    var state = GitRepositoryState{};
    state.merge_changes = try allocator.alloc(GitChange, 1);
    state.merge_changes[0] = .{
        .path = try allocator.dupe(u8, "conflict.zig"),
        .status = 'U',
        .conflict = .{ 'U', 'U' },
    };
    state.index_changes = try allocator.alloc(GitChange, 1);
    state.index_changes[0] = .{ .path = try allocator.dupe(u8, "staged.zig"), .status = 'M' };
    state.working_tree_changes = try allocator.alloc(GitChange, 1);
    state.working_tree_changes[0] = .{ .path = try allocator.dupe(u8, "working.zig"), .status = 'M' };
    state.untracked_changes = try allocator.alloc(GitChange, 1);
    state.untracked_changes[0] = .{ .path = try allocator.dupe(u8, "new.zig"), .status = '?' };
    return state;
}

test "repository: submodule changes expose parent repository patch URIs" {
    const a = testing.allocator;
    var fake = FakeDelegate{};
    fake.init();
    var state = try makeState(a);
    state.index_changes[0].submodule = true;
    state.working_tree_changes[0].submodule = true;
    const repository = try GitRepository.create(a, test_root, state, &fake.base);
    defer repository.destroy();
    state.deinit(a);
    var host: TestHost = .{};
    const provider = try Repository.create(a, null, repository, test_root, .{ .context = &host, .open_resource = TestHost.openChange });
    defer provider.destroy();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]usize{ 1, 2 }, [_][]const u8{ "index", "wt" }) |group, ref| {
        const resource = provider.groups[group].resources.items[0];
        try testing.expect(resource.submodule);
        try testing.expect(resource.iface.multi_diff_original_uri == null);
        const uri = try std.Uri.parse(resource.iface.multi_diff_modified_uri.?);
        const params = try @import("uri.zig").fromGitUri(arena.allocator(), uri);
        try testing.expectEqualStrings(resource.absolute_path, params.path);
        try testing.expectEqualStrings(test_root, params.submoduleOf.?);
        try testing.expectEqualStrings(ref, params.ref);
        try testing.expect(std.mem.endsWith(u8, try @import("../../../vs/base/common/stdUri.zig").fsPath(uri, arena.allocator()), ".diff"));
    }
}

test "repository: groups, status letters and resource opening" {
    const allocator = testing.allocator;
    var fake = FakeDelegate{};
    fake.init();
    var state = try makeState(allocator);
    const repository = try GitRepository.create(allocator, test_root, state, &fake.base);
    defer repository.destroy();
    state.deinit(allocator);

    var host = TestHost{};
    const provider = try Repository.create(allocator, null, repository, test_root, .{
        .context = &host,
        .open_resource = TestHost.openChange,
    });
    defer provider.destroy();

    const interface = provider.interface();
    try testing.expectEqualStrings("Git", interface.label);
    try testing.expectEqualStrings("repo", interface.name);
    const groups = interface.groups();
    try testing.expectEqual(@as(usize, 4), groups.len);
    try testing.expectEqualStrings("Merge Changes", groups[0].label);
    try testing.expectEqualStrings("Staged Changes", groups[1].label);
    try testing.expectEqualStrings("Changes", groups[2].label);

    try testing.expectEqual(@as(usize, 1), groups[0].resources().len);
    try testing.expectEqual(@as(u8, 'U'), provider.groups[0].resources.items[0].status);
    const merge_decorations = groups[0].resources()[0].decorations;
    try testing.expectEqualStrings("!", merge_decorations.letter.?);
    try testing.expectEqualStrings("Conflict: Both Modified", merge_decorations.tooltip.?);
    try testing.expectEqualStrings("gitDecoration.conflictingResourceForeground", merge_decorations.color.?);

    const staged_decorations = groups[1].resources()[0].decorations;
    try testing.expectEqualStrings("M", staged_decorations.letter.?);
    try testing.expectEqualStrings("Index Modified", staged_decorations.tooltip.?);
    try testing.expectEqualStrings("gitDecoration.stageModifiedResourceForeground", staged_decorations.color.?);

    try testing.expectEqual(@as(usize, 2), groups[2].resources().len);
    const working_decorations = groups[2].resources()[0].decorations;
    try testing.expectEqualStrings("M", working_decorations.letter.?);
    try testing.expectEqualStrings("Modified", working_decorations.tooltip.?);
    try testing.expectEqualStrings("gitDecoration.modifiedResourceForeground", working_decorations.color.?);
    const untracked_decorations = groups[2].resources()[1].decorations;
    try testing.expectEqualStrings("U", untracked_decorations.letter.?);
    try testing.expectEqualStrings("Untracked", untracked_decorations.tooltip.?);
    try testing.expectEqualStrings("gitDecoration.untrackedResourceForeground", untracked_decorations.color.?);
    try testing.expect(!untracked_decorations.faded);
    const expected_untracked = try std.fs.path.join(allocator, &.{ test_root, "new.zig" });
    defer allocator.free(expected_untracked);
    try testing.expectEqualStrings(expected_untracked, groups[2].resources()[1].source_path);
    try testing.expectEqual(@as(usize, 4), provider.count());

    try groups[1].resources()[0].open(false);
    try testing.expectEqual(@as(usize, 1), host.opened);

    try testing.expectEqual(@as(usize, 2), provider.quickDiffProviders().len);
}

test "repository: refresh rebuilds from the repository state" {
    const allocator = testing.allocator;
    var fake = FakeDelegate{};
    fake.init();
    var state = try makeState(allocator);
    const repository = try GitRepository.create(allocator, test_root, state, &fake.base);
    defer repository.destroy();
    state.deinit(allocator);

    var host = TestHost{};
    const provider = try Repository.create(allocator, null, repository, test_root, .{
        .context = &host,
        .open_resource = TestHost.openChange,
    });
    defer provider.destroy();

    try testing.expectEqual(@as(usize, 4), provider.count());
    var next = GitRepositoryState{};
    next.index_changes = try allocator.alloc(GitChange, 1);
    next.index_changes[0] = .{ .path = try allocator.dupe(u8, "only-staged.zig"), .status = 'A' };
    defer next.deinit(allocator);
    try repository.updateState(next, null);

    try provider.refresh();
    try testing.expectEqual(@as(usize, 1), provider.count());
    const groups = provider.interface().groups();
    const expected_staged = try std.fs.path.join(allocator, &.{ test_root, "only-staged.zig" });
    defer allocator.free(expected_staged);
    try testing.expectEqualStrings(expected_staged, groups[1].resources()[0].source_path);
}

test "repository: file changes debounce status, wait for focus and respect autorefresh" {
    const allocator = testing.allocator;
    var fake = FakeDelegate{};
    fake.init();
    const repository = try GitRepository.create(allocator, test_root, .{}, &fake.base);
    defer repository.destroy();

    const HostState = struct {
        enabled: bool = true,
        refreshes: usize = 0,
        fn fire(service: files.IFileService, kind: files.FileChangeType, path: []const u8) !void {
            const a = testing.allocator;
            const encoded = try @import("../../../vs/base/common/stdUri.zig").encodedResource(a, .{ .scheme = "file", .path = .{ .raw = path } });
            defer a.free(encoded);
            var event = try files.FileChangesEvent.init(a, &.{.{ .type = kind, .resource = encoded }}, builtin.os.tag != .linux);
            defer event.deinit();
            try service.on_did_files_change.fire(event);
        }
        fn enabledForWindow(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.enabled;
        }
        fn refreshStatus(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.refreshes += 1;
        }
    };
    var host = HostState{};
    var window = dispatch.Queue{ .io = testing.io };
    var file_service = @import("../../../vs/platform/files/common/fileService.zig").ProviderFileService.init(allocator);
    defer file_service.deinit();
    const provider = try Repository.create(allocator, null, repository, test_root, .{
        .context = &host,
        .open_resource = TestHost.openChange,
        .auto_refresh = HostState.enabledForWindow,
        .refresh = HostState.refreshStatus,
    });
    defer provider.destroy();
    provider.attachWindow(&window);
    try provider.listenForFileChanges(file_service.interface());
    const index = try std.fs.path.join(allocator, &.{ test_root, ".git", "index" });
    defer allocator.free(index);
    const index_lock = try std.mem.concat(allocator, u8, &.{ index, ".lock" });
    defer allocator.free(index_lock);
    provider.dot_git = .{
        .path = try allocator.dupe(u8, std.fs.path.dirname(index).?),
        .common_path = try allocator.dupe(u8, std.fs.path.dirname(index).?),
    };
    try HostState.fire(file_service.interface(), .ADDED, index_lock);
    try testing.expect(provider.status_timer.at == null);
    host.enabled = false;
    try HostState.fire(file_service.interface(), .UPDATED, index);
    try testing.expect(provider.status_timer.at == null);
    host.enabled = true;
    try HostState.fire(file_service.interface(), .UPDATED, index);
    try HostState.fire(file_service.interface(), .UPDATED, index);
    const due = provider.status_timer.at.?;
    try testing.expect(!window.dispatch(due - 1));
    provider.onWindowFocus(false);
    try testing.expect(!window.dispatch(due));
    try testing.expectEqual(@as(usize, 0), host.refreshes);
    provider.onWindowFocus(true);
    try testing.expect(window.dispatch(due));
    try testing.expectEqual(@as(usize, 1), host.refreshes);
    const deleted_file = try std.fs.path.join(allocator, &.{ test_root, "removed.txt" });
    defer allocator.free(deleted_file);
    try HostState.fire(file_service.interface(), .DELETED, deleted_file);
    try testing.expect(!window.dispatch(due + 4999));
    try testing.expect(window.dispatch(due + 5000));
    try testing.expectEqual(@as(usize, 2), host.refreshes);
}

test "repository: operation stays pending while its completion is suspended" {
    const allocator = testing.allocator;
    var fake: FakeDelegate = .{};
    fake.init();
    const repository = try GitRepository.create(allocator, test_root, .{}, &fake.base);
    defer repository.destroy();
    const git = try Git.init(allocator, .{ .io = testing.io });
    defer git.deinit();
    var scheduler = try @import("ui").WorkerIo.init(allocator, testing.io, .{});
    defer scheduler.deinit();
    var window = dispatch.Queue.initWithWorkerIo(&scheduler);
    defer window.joinHandlers();
    var host: TestHost = .{};
    const provider = try Repository.create(allocator, git, repository, test_root, .{ .context = &host, .open_resource = TestHost.openChange });
    defer provider.destroy();
    provider.attachWindow(&window);

    const Probe = struct {
        io: std.Io,
        entered: bool = false,
        finished: bool = false,
        release: std.Io.Event = .unset,
        operation_reported: bool = false,
        reported_before_completion: bool = false,

        fn onOperation(result: operation_mod.OperationResult, self: *@This()) !void {
            self.operation_reported = result.operation.kind == .sync and result.failure == null;
        }

        fn complete(ctx: *anyopaque, result: anyerror!void) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            result catch return;
            self.reported_before_completion = self.operation_reported;
            self.entered = true;
            self.release.waitUncancelable(self.io);
            self.finished = true;
        }
        fn dispose(_: *anyopaque) void {}
    };
    var probe: Probe = .{ .io = window.io };
    const listener = try provider.on_did_run_operation.listenDisposable(&probe, Probe.onOperation);
    defer listener.dispose();
    try provider.startOperation(operation_mod.sync, .{ .sync_check = .{ .fetch_on_pull = false, .ignore_rebase_warning = true } }, .{
        .context = &probe,
        .complete = Probe.complete,
        .dispose = Probe.dispose,
    });
    const deadline = time.milliTimestamp(testing.io) + 5000;
    while (!probe.entered and time.milliTimestamp(testing.io) < deadline) {
        _ = window.dispatch(time.milliTimestamp(testing.io));
    }
    const pending = provider.hasPendingOperations();
    const idle = provider.isOperationIdle();
    probe.release.set(window.io);
    while (probe.entered and !probe.finished) _ = window.dispatch(time.milliTimestamp(testing.io));
    try testing.expect(probe.entered and probe.finished);
    try testing.expect(probe.reported_before_completion);
    try testing.expect(pending and !idle);
    try testing.expect(!provider.hasPendingOperations() and provider.isOperationIdle());
}

test "repository: automatic status publishes detached reads on the window and coalesces changes" {
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const Setup = struct {
        fn gitCommand(a: Allocator, path: []const u8, argv: []const []const u8) !void {
            const result = std.process.run(a, testing.io, .{
                .argv = argv,
                .cwd = .{ .path = path },
                .stdout_limit = .limited(1024 * 1024),
                .stderr_limit = .limited(1024 * 1024),
            }) catch return error.SkipZigTest;
            defer a.free(result.stdout);
            defer a.free(result.stderr);
            try testing.expect(result.term.success());
        }
        fn tick(context: *anyopaque, _: i64, _: bool) bool {
            const called: *bool = @ptrCast(@alignCast(context));
            called.* = true;
            return true;
        }
    };
    try Setup.gitCommand(allocator, root, &.{ "git", "init" });
    try Setup.gitCommand(allocator, root, &.{ "git", "-c", "user.name=Test User", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "initial" });
    const git = try Git.init(allocator, .{ .io = io, .timeout_ms = 20_000 });
    defer git.deinit();
    _ = (try git.openRepository(root)) orelse return error.SkipZigTest;
    const repository = git.repositoryForRoot(root).?;
    var scheduler = try @import("ui").WorkerIo.init(allocator, io, .{});
    defer scheduler.deinit();
    var window = dispatch.Queue.initWithWorkerIo(&scheduler);
    const HostState = struct {
        refs_changed: bool = false,
        owner: std.Thread.Id,
    };
    var host = HostState{ .owner = std.Thread.getCurrentId() };
    const provider = try Repository.create(allocator, git, repository, root, .{
        .context = &host,
        .open_resource = TestHost.openChange,
    });
    defer provider.destroy();
    const run_on_change = @import("../../../vs/base/common/observableInternal/utils/runOnChange.zig");
    const refs_reaction = try run_on_change.runOnChange(
        @import("../../../vs/workbench/contrib/scm/common/history.zig").ISCMHistoryItemRefsChangeEvent,
        void,
        allocator,
        provider.history.?.interface().history_item_ref_changes.?,
        &host,
        struct {
            fn changed(self: *HostState, _: @import("../../../vs/workbench/contrib/scm/common/history.zig").ISCMHistoryItemRefsChangeEvent, _: @import("../../../vs/workbench/contrib/scm/common/history.zig").ISCMHistoryItemRefsChangeEvent, _: []const void) !void {
                std.debug.assert(self.owner == std.Thread.getCurrentId());
                self.refs_changed = true;
            }
        }.changed,
    );
    defer refs_reaction.destroy();
    provider.attachWindow(&window);
    try testing.expectEqual(@as(usize, 0), provider.count());
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "new\n" });
    const changed = try std.fs.path.join(allocator, &.{ root, "new.txt" });
    defer allocator.free(changed);
    provider.onFileChange(changed);
    const due = provider.status_timer.at.?;
    try testing.expect(!window.dispatch(due));
    try testing.expect(provider.status_job != null);
    try testing.expectEqual(@as(usize, 0), provider.count());
    provider.onFileChange(changed);
    provider.onFileChange(changed);
    try testing.expect(provider.refresh_after_status);
    try testing.expect(provider.status_timer.at == null);

    var ticked = false;
    var input = dispatch.Task{ .queue = &window, .context = &ticked, .run = Setup.tick };
    input.schedule(due);
    defer input.schedule(null);
    try testing.expect(window.dispatch(due));
    try testing.expect(ticked);
    try testing.expectEqual(@as(usize, 0), provider.count());
    const deadline = time.milliTimestamp(std.testing.io) + 20_000;
    while (provider.status_job != null and time.milliTimestamp(std.testing.io) < deadline) {
        _ = window.dispatch(time.milliTimestamp(std.testing.io));
        if (provider.status_job != null) try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(provider.status_job == null);
    try testing.expectEqual(@as(usize, 1), provider.count());
    // A working-tree change without any ref delta must not publish a
    // `historyItemRefChanges` notification (matching upstream ExtHostSCM).
    try testing.expect(!host.refs_changed);
    try testing.expect(!provider.refresh_after_status);
    try testing.expectEqual(provider.next_status_at, provider.status_timer.at.?);

    // A second refresh can be canceled before its detached work publishes.
    _ = window.dispatch(provider.next_status_at);
    try testing.expect(provider.status_job != null);
    provider.cancelStatusJob();
    try testing.expect(provider.status_job == null);
    try testing.expect(!window.dispatch(time.milliTimestamp(std.testing.io)));

    // External ref changes (such as an external commit or new branch) are
    // picked up by automatic status refreshes and publish a ref delta.
    const history = provider.history.?;
    const previous = try allocator.dupe(u8, history.interface().currentRef().?.revision.?);
    defer allocator.free(previous);
    try Setup.gitCommand(allocator, root, &.{ "git", "-c", "user.name=Test User", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "external" });
    provider.onFileChange(changed);
    const second_due = provider.status_timer.at.?;
    _ = window.dispatch(second_due);
    const second_deadline = time.milliTimestamp(std.testing.io) + 20_000;
    while (provider.status_job != null and time.milliTimestamp(std.testing.io) < second_deadline) {
        _ = window.dispatch(time.milliTimestamp(std.testing.io));
        if (provider.status_job != null) try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(provider.status_job == null);
    try testing.expect(!std.mem.eql(u8, previous, history.interface().currentRef().?.revision.?));
    try testing.expect(host.refs_changed);
}
