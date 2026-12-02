// Port of the native commit, resource, checkout, sync and publish command subset
// of vscode/extensions/git/src/commands.ts. The smart-commit, empty-commit and
// signing settings follow upstream; branch protection and async operation
// progress are not ported (they depend on the Git extension API and an
// asynchronous operation manager). Commands own their captured paths and report results
// to the status and repository-refresh boundary; there is no Workbench
// dependency.
const std = @import("std");
const Allocator = std.mem.Allocator;
const repository_mod = @import("repository.zig");
const git_mod = @import("git.zig");
const SnapshotSource = @import("../../../vs/editor/browser/widget/diffEditor/diffProviderFactoryService.zig").SnapshotSource;
const history_source = @import("../../../vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig").ScmHistoryItemResolver;
const IConfigurationService = @import("../../../vs/platform/configuration/common/configuration.zig").IConfigurationService;
const ConfigurationTarget = @import("../../../vs/platform/configuration/common/configuration.zig").ConfigurationTarget;
const IEditorService = @import("../../../vs/workbench/services/editor/common/editorService.zig").IEditorService;

const statusbar_mod = @import("statusbar.zig");
const scm = @import("../../../vs/workbench/contrib/scm/common/scm.zig");
const CommitAction = scm.CommitAction;
const dialogs = @import("../../../vs/platform/dialogs/common/dialogs.zig");
const FileChange = @import("../../../vs/platform/files/common/files.zig").FileChange;
const history = @import("../../../vs/workbench/contrib/scm/common/history.zig");

pub const Commands = struct {
    allocator: Allocator,
    repository: *repository_mod.Repository,
    configuration: ?IConfigurationService,
    host: Host,

    pub const Host = struct {
        context: *anyopaque,
        report_status: *const fn (*anyopaque, []const u8) void,
        did_run_operation: *const fn (*anyopaque) void,
        resources: ?ResourceHost = null,
    };

    pub const ResourceHost = struct {
        io: std.Io,
        dialogs: dialogs.IDialogService,
        resolve_repository: *const fn (*anyopaque, []const u8) ?*repository_mod.Repository,
        open_path: *const fn (*anyopaque, []const u8) anyerror!void,
        open_resource: *const fn (*anyopaque, std.Uri, []const u8) anyerror!void,
        open_diff: *const fn (*anyopaque, []const u8, git_mod.DiffRef, git_mod.DiffRef) anyerror!void,
        open_ref_diff: *const fn (*anyopaque, []const u8, ?[]const u8, ?[]const u8, []const u8, []const u8, []const u8) anyerror!void,
        focus_editor: *const fn (*anyopaque) void,
        refresh: *const fn (*anyopaque) void,
        files_changed: *const fn (*anyopaque, []const FileChange) void,
        request_frame: *const fn (*anyopaque) void,
    };

    pub fn openChange(self: Commands, resource: *repository_mod.GitScmResource) !void {
        const host = self.host.resources orelse return error.ResourceActionsUnavailable;
        if (resource.submodule) {
            // The upstream change command opens the one parent-repository
            // patch as a regular read-only resource, rather than diffing the
            // submodule's directory or the Gitlink object.
            const uri = try std.Uri.parse(resource.iface.multi_diff_modified_uri orelse return error.DiffResourceUnavailable);
            try host.open_resource(self.host.context, uri, std.fs.path.basename(resource.absolute_path));
            return;
        }
        if (resource.mergeComparison()) |comparison| {
            try host.open_ref_diff(self.host.context, resource.absolute_path, null, comparison.left, comparison.right, "Base", comparison.title);
            return;
        }
        // An index rename compares the old HEAD path with the new index
        // path, not two revisions of the renamed destination.
        if (resource.kind == .index and resource.status == 'R') if (resource.original_path) |old_path| {
            try host.open_ref_diff(self.host.context, resource.absolute_path, old_path, "HEAD", "", "HEAD", "Index");
            return;
        };
        if (resource.provider.diffRefsForResource(resource)) |refs| {
            try host.open_diff(self.host.context, resource.absolute_path, refs.left, refs.right);
        } else try host.open_path(self.host.context, resource.absolute_path);
    }

    pub fn openHistoryChange(self: Commands, item: *const history.ISCMHistoryItem, change: *const history.ISCMHistoryItemChange, revision: []const u8) !void {
        const host = self.host.resources orelse return error.ResourceActionsUnavailable;
        const display = if (std.mem.eql(u8, revision, item.id)) item.display_id orelse item.id else revision[0..@min(revision.len, 7)];
        if (item.parent_ids.len > 0) {
            const parent = item.parent_ids[0];
            const parent_label = if (item.display_id) |id| parent[0..@min(parent.len, id.len)] else parent;
            return host.open_ref_diff(self.host.context, change.path, change.original_path, parent, revision, parent_label, display);
        }
        return host.open_ref_diff(self.host.context, change.path, change.original_path, null, revision, "Empty", display);
    }

    /// Native Git commands own the resource-group and rename-path decisions.
    /// This is the single-resource subset of stage, unstage, open and clean.
    pub fn runResourceAction(self: Commands, action: scm.ResourceAction, resource: *scm.ISCMResource) !void {
        const host = self.host.resources orelse return error.ResourceActionsUnavailable;
        const git_resource: *repository_mod.GitScmResource = @ptrCast(@alignCast(resource.context));
        const provider = git_resource.provider;
        switch (action) {
            .open_file => {
                if (git_resource.status == 'D') {
                    try self.openChange(git_resource);
                } else {
                    try host.open_path(self.host.context, git_resource.absolute_path);
                    host.focus_editor(self.host.context);
                }
            },
            .open_change => try self.openChange(git_resource),
            .stage, .unstage => {
                const head = provider.repository.stateRef().head;
                const has_head = if (head) |branch| branch.ref.commit != null else false;
                const operation: git_mod.Git.ResourceAction = if (action == .stage) .stage else if (has_head) .unstage else .unstage_unborn;
                var paths = [_][]const u8{ git_resource.relative_path, "" };
                var count: usize = 1;
                if (git_resource.status == 'R') {
                    if (git_resource.original_path) |path| {
                        paths[1] = path;
                        count += 1;
                    }
                }
                try provider.runResourceAction(operation, paths[0..count]);
                host.refresh(self.host.context);
            },
            .discard => try self.confirmDiscard(git_resource),
        }
    }

    /// The current local clean command confirms one working-tree or untracked
    /// file. Trash/undo, bulk selection and checkout conflict dialogs remain
    /// unported. Keep the resource identity copied until confirmation, then
    /// resolve and validate the current repository rather than a stale row.
    fn confirmDiscard(self: Commands, resource: *const repository_mod.GitScmResource) !void {
        const host = self.host.resources orelse return error.ResourceActionsUnavailable;
        if (host.dialogs.hasDialog()) return error.DialogAlreadyOpen;
        if (resource.kind != .working and resource.kind != .untracked) return error.InvalidScmResource;
        const untracked = resource.kind == .untracked;
        const message = try std.fmt.allocPrint(self.allocator, "{s} {s}?", .{ if (untracked) "Permanently delete the untracked file" else "Discard working tree changes to", resource.relative_path });
        defer self.allocator.free(message);
        const root = try self.allocator.dupe(u8, resource.provider.root);
        errdefer self.allocator.free(root);
        const path = try self.allocator.dupe(u8, resource.relative_path);
        errdefer self.allocator.free(path);
        const pending = try self.allocator.create(DiscardConfirmation);
        errdefer self.allocator.destroy(pending);
        pending.* = .{ .allocator = self.allocator, .host = self.host, .root = root, .path = path, .untracked = untracked };
        _ = try host.dialogs.confirm(.{
            .message = message,
            .detail = if (untracked) "This deletes the file from disk." else "This restores the file from the Git index.",
            .primary_button = if (untracked) "Delete" else "Discard",
            .initial_focus = 1,
        }, .{ .context = pending, .complete = DiscardConfirmation.complete, .dispose = DiscardConfirmation.dispose });
    }

    const DiscardConfirmation = struct {
        allocator: Allocator,
        host: Host,
        root: []u8,
        path: []u8,
        untracked: bool,

        fn complete(context: *anyopaque, result: dialogs.IConfirmationResult) void {
            const self: *DiscardConfirmation = @ptrCast(@alignCast(context));
            if (!result.confirmed) return;
            self.resolve() catch |err| {
                var buffer: [256]u8 = undefined;
                self.host.report_status(self.host.context, std.fmt.bufPrint(&buffer, "Discard failed: {s}", .{@errorName(err)}) catch "Discard failed");
            };
        }

        fn dispose(context: *anyopaque) void {
            const self: *DiscardConfirmation = @ptrCast(@alignCast(context));
            self.allocator.free(self.root);
            self.allocator.free(self.path);
            self.allocator.destroy(self);
        }

        fn resolve(self: *DiscardConfirmation) !void {
            const host = self.host.resources orelse return error.ResourceActionsUnavailable;
            const context = self.host.context;
            const provider = host.resolve_repository(context, self.root) orelse return error.NoRepository;
            if (!std.mem.eql(u8, provider.root, self.root)) return error.RepositoryChanged;
            const git = provider.git orelse return error.NoGit;
            const absolute = try std.fs.path.join(self.allocator, &.{ self.root, self.path });
            defer self.allocator.free(absolute);
            defer host.refresh(context);
            var state = try git.status(self.root);
            defer state.deinit(git.allocator);
            const candidates = if (self.untracked) state.untracked_changes else state.working_tree_changes;
            const change = for (candidates) |candidate| {
                if (std.mem.eql(u8, candidate.path, self.path)) break candidate;
            } else return error.ChangeNoLongerAvailable;
            if (self.untracked) {
                // Refuse a directory that replaced the confirmed file.
                try std.Io.Dir.cwd().deleteFile(host.io, absolute);
                host.request_frame(context);
                return;
            }
            if (change.status == 'R' and change.original_path != null) {
                try git.runResourceAction(self.root, .restore, &.{ self.path, change.original_path.? });
                const original = try std.fs.path.join(self.allocator, &.{ self.root, change.original_path.? });
                defer self.allocator.free(original);
                host.files_changed(context, &.{.{ .type = .UPDATED, .resource = original }});
            } else {
                try git.runResourceAction(self.root, .restore, &.{self.path});
            }
            host.files_changed(context, &.{.{ .type = .UPDATED, .resource = absolute }});
        }
    };

    fn status(self: Commands, comptime format: []const u8, args: anytype) void {
        var buffer: [256]u8 = undefined;
        self.host.report_status(self.host.context, std.fmt.bufPrint(&buffer, format, args) catch "Git command failed");
    }

    pub fn remote(self: Commands, action: git_mod.Git.RemoteAction, remote_name: ?[]const u8) !void {
        const git = self.repository.git orelse return error.NoGit;
        try git.runRemoteAction(self.repository.root, action, remote_name);
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `Repository.checkout`: switch HEAD and refresh status/history.
    /// `git.pullBeforeCheckout` fast-forwards the target branch first, and a
    /// dirty worktree propagates `error.DirtyWorkTree` so the UI offers the
    /// upstream recovery choices.
    pub fn checkout(self: Commands, treeish: []const u8, options: git_mod.Git.CheckoutOptions) !void {
        const git = self.repository.git orelse return error.NoGit;
        if (!options.detached and self.configBool("git.pullBeforeCheckout", false)) {
            self.fastForwardBranch(treeish) catch {};
        }
        try git.checkout(self.repository.root, treeish, options);
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `Repository.fastForwardBranch`.
    fn fastForwardBranch(self: Commands, name: []const u8) !void {
        const git = self.repository.git orelse return error.NoGit;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const branch = (try git.getBranch(allocator, self.repository.root, name)) orelse return;
        const upstream = branch.upstream orelse return;
        const branch_name = branch.ref.name orelse return;
        const refspec = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ upstream.name, branch_name });
        git.fetchRef(self.repository.root, upstream.remote, refspec) catch |err| switch (err) {
            error.BranchFastForwardRejected => return,
            else => return err,
        };
    }

    fn configBool(self: Commands, key: []const u8, default: bool) bool {
        const configuration = self.configuration orelse return default;
        return configuration.getBool(key, default);
    }

    /// Upstream `_stash` without the unsaved-document prompt (the terminal Git
    /// command owns no text documents).
    pub fn stash(self: Commands, include_untracked: bool) !void {
        const git = self.repository.git orelse return error.NoGit;
        try git.createStash(self.repository.root, null, include_untracked, false);
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `stashPopLatest`.
    pub fn stashPopLatest(self: Commands) !void {
        const git = self.repository.git orelse return error.NoGit;
        try git.popStash(self.repository.root, null);
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `cleanAll` for the dirty-worktree checkout recovery: restores
    /// tracked working-tree changes and deletes untracked files.
    pub fn discardAllWorkingChanges(self: Commands) !void {
        const host = self.host.resources orelse return error.ResourceActionsUnavailable;
        const git = self.repository.git orelse return error.NoGit;
        var state = try git.status(self.repository.root);
        defer state.deinit(git.allocator);
        var restore_paths = std.array_list.Managed([]const u8).init(self.allocator);
        defer restore_paths.deinit();
        for (state.working_tree_changes) |change| {
            if (change.path.len == 0) continue;
            try restore_paths.append(change.path);
            if (change.original_path) |original| try restore_paths.append(original);
        }
        if (restore_paths.items.len > 0) try git.runResourceAction(self.repository.root, .restore, restore_paths.items);
        for (state.untracked_changes) |change| {
            if (change.path.len == 0) continue;
            const absolute = try std.fs.path.join(self.allocator, &.{ self.repository.root, change.path });
            defer self.allocator.free(absolute);
            const stat = std.Io.Dir.cwd().statFile(host.io, absolute, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (stat.kind == .directory) {
                try std.Io.Dir.cwd().deleteTree(host.io, absolute);
            } else {
                try std.Io.Dir.cwd().deleteFile(host.io, absolute);
            }
        }
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `CheckoutRemoteHeadItem.run`: prefer an existing local branch
    /// that tracks the remote ref, otherwise create a tracking branch.
    pub fn checkoutRemote(self: Commands, remote_ref: []const u8) !void {
        const git = self.repository.git orelse return error.NoGit;
        if (try git.findTrackingBranch(self.allocator, self.repository.root, remote_ref)) |branch| {
            defer self.allocator.free(branch);
            try git.checkout(self.repository.root, branch, .{});
        } else {
            try git.checkout(self.repository.root, remote_ref, .{ .track = true });
        }
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `Repository.branch`: create a branch and optionally check it
    /// out (`git checkout -q -b <name> --no-track [ref]`).
    pub fn createBranch(self: Commands, name: []const u8, check_out: bool, ref: ?[]const u8) !void {
        const git = self.repository.git orelse return error.NoGit;
        try git.createBranch(self.repository.root, name, check_out, ref);
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `git.checkoutDetached`: `git checkout --detach <treeish>`.
    pub fn checkoutDetached(self: Commands, treeish: []const u8) !void {
        const git = self.repository.git orelse return error.NoGit;
        try git.checkout(self.repository.root, treeish, .{ .detached = true });
        self.host.did_run_operation(self.host.context);
    }

    /// Upstream `CommandCenter._sync`: pull the configured upstream and push
    /// local commits. Commands are synchronous in the terminal, so progress
    /// and cancellation are not represented.
    pub fn sync(self: Commands, rebase: bool) !void {
        const repository = self.repository;
        const git = repository.git orelse return error.NoGit;
        const head = repository.repository.stateRef().head orelse return;
        defer self.host.did_run_operation(self.host.context);
        if (self.configBool("git.fetchOnPull", false)) try git.runRemoteAction(repository.root, .fetch, null);

        // Upstream checkIfMaybeRebased runs after the optional fetch and before
        // the pull. The caller resumes through `resumeSync` after the warning.
        if (head.upstream != null and !self.configBool("git.ignoreRebaseWarning", false)) {
            if (head.ref.name) |branch_name| {
                if (try git.maybeRebased(self.allocator, repository.root, branch_name)) return error.MaybeRebased;
            }
        }
        try self.pullAndPush(rebase);
    }

    /// Upstream `Repository.sync` after the maybe-rebased warning was accepted.
    pub fn resumeSync(self: Commands, rebase: bool) !void {
        defer self.host.did_run_operation(self.host.context);
        try self.pullAndPush(rebase);
    }

    fn pullAndPush(self: Commands, rebase: bool) !void {
        const repository = self.repository;
        const git = repository.git orelse return error.NoGit;
        const head = repository.repository.stateRef().head orelse return;
        const config = self.configuration;

        if (head.upstream) |upstream| {
            try git.pull(repository.root, .{
                .remote = upstream.remote,
                .branch = upstream.name,
                .rebase = rebase,
                .tags = if (config) |service| service.getBool("git.pullTags", true) else true,
                .auto_stash = if (config) |service| service.getBool("git.autoStash", false) else false,
            });
            const read_only = for (repository.repository.stateRef().remotes) |remote_entry| {
                if (std.mem.eql(u8, remote_entry.name, upstream.remote)) break remote_entry.is_read_only;
            } else false;
            if (read_only) return;
            const should_push = if (head.ahead) |ahead| ahead > 0 else true;
            if (!should_push) return;
            const branch = head.ref.name orelse return;
            const refspec = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ branch, upstream.name });
            defer self.allocator.free(refspec);
            try git.push(repository.root, .{
                .remote = upstream.remote,
                .refspec = refspec,
                .follow_tags = if (config) |service| service.getBool("git.followTagsWhenSync", false) else false,
            });
        } else {
            try git.runRemoteAction(repository.root, .push, null);
        }
    }

    fn finishCommit(self: Commands, action: CommitAction) void {
        if (action == .sync) {
            self.remote(.pull, null) catch |err| {
                self.status("Committed, but pull failed: {s}", .{@errorName(err)});
                return;
            };
        }
        if (action == .push or action == .sync) {
            self.remote(.push, null) catch |err| {
                self.status("Committed, but push failed: {s}", .{@errorName(err)});
                return;
            };
        }
        self.status("Committed", .{});
    }

    /// Upstream `CommitOptions` subset applied by `Repository.commit`.
    pub const CommitRequest = struct {
        action: CommitAction = .commit,
        /// Smart commit: stage all working-tree and untracked changes.
        all: bool = false,
        sign_commit: ?bool = null,
        sign_off: bool = false,
        empty: bool = false,
    };

    pub fn commit(self: Commands, message: []const u8, request: CommitRequest) !void {
        const action = request.action;
        const provider = self.repository;
        const state = provider.repository.stateRef();
        if (message.len == 0 and action != .amend) {
            self.status("Commit message is required", .{});
            return error.EmptyCommitMessage;
        }
        if (state.merge_changes.len > 0) {
            self.status("Resolve the merge conflicts before committing", .{});
            return error.UnresolvedConflicts;
        }
        const total = state.index_changes.len +
            state.working_tree_changes.len +
            state.untracked_changes.len;
        if (total == 0 and action != .amend and !request.empty) {
            self.status("No changes to commit", .{});
            return error.NoChanges;
        }

        const git = provider.git orelse {
            self.status("Commit failed: Git is not available", .{});
            return error.NoGit;
        };

        const options = git_mod.GitCommitOptions{
            .amend = action == .amend,
            .sign_commit = request.sign_commit,
            .sign_off = request.sign_off,
            .allow_empty = request.empty,
        };
        if (state.index_changes.len > 0 or total == 0) {
            git.commitFiles(provider.root, &.{}, message, options) catch |err| {
                self.status("Commit failed: {s}", .{@errorName(err)});
                return err;
            };
            self.host.did_run_operation(self.host.context);
            self.finishCommit(action);
            return;
        }

        // Smart commit: stage all working-tree (and, unless
        // `git.smartCommitChanges=tracked`, untracked) changes first.
        if (!request.all) {
            self.status("No staged changes to commit", .{});
            return error.NothingStaged;
        }
        var tracked_only = false;
        if (self.configuration) |configuration| {
            if (configuration.getValue("git.smartCommitChanges")) |value| {
                switch (value.*) {
                    .string => |text| tracked_only = std.mem.eql(u8, text, "tracked"),
                    else => {},
                }
            }
        }
        var files = std.array_list.Managed([]const u8).init(self.allocator);
        defer files.deinit();
        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();
        const working_paths = try uniqueChangePaths(&seen, state.working_tree_changes, files.allocator);
        defer files.allocator.free(working_paths);
        try files.appendSlice(working_paths);
        if (!tracked_only) {
            const untracked_paths = try uniqueChangePaths(&seen, state.untracked_changes, files.allocator);
            defer files.allocator.free(untracked_paths);
            try files.appendSlice(untracked_paths);
        }
        if (files.items.len == 0) {
            self.status("No tracked changes to commit", .{});
            return error.NothingStaged;
        }
        git.commitFiles(provider.root, files.items, message, options) catch |err| {
            self.status("Commit failed: {s}", .{@errorName(err)});
            return err;
        };
        self.host.did_run_operation(self.host.context);
        self.finishCommit(action);
    }

    fn uniqueChangePaths(
        seen: *std.StringHashMap(void),
        changes: []const repository_mod.GitChange,
        allocator: Allocator,
    ) ![]const []const u8 {
        var paths = std.array_list.Managed([]const u8).init(allocator);
        errdefer paths.deinit();
        for (changes) |change| {
            if (change.path.len == 0) continue;
            if (seen.contains(change.path)) continue;
            try seen.put(change.path, {});
            try paths.append(change.path);
        }
        return paths.toOwnedSlice();
    }
};

// Native counterpart of the command registration and publish picker in
// extensions/git/src/commands.ts. The UI host implements the generic selected
// SCM resource, input commit and editor-opening contracts.
const platform_actions = @import("../../../vs/platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor;
const QuickInputService = @import("../../../vs/platform/quickinput/browser/quickInputService.zig").QuickInputService;
const QuickPick = @import("../../../vs/platform/quickinput/browser/quickInput.zig").QuickPick;
const QuickPickItem = @import("../../../vs/platform/quickinput/common/quickInput.zig").QuickPickItem;
const Model = @import("model.zig").Model;

const staging = @import("staging.zig");
const QuickDiffActionContext = @import("../../../vs/workbench/contrib/scm/browser/quickDiffWidget.zig").QuickDiffActionContext;
const HunkContext = @import("../../../vs/editor/browser/widget/diffEditor/features/gutterFeature.zig").DiffEditorSelectionHunkToolbarContext;
const CommandArgument = @import("../../../vs/platform/commands/common/commands.zig").CommandArgument;
const Expr = @import("../../../vs/platform/contextkey/common/contextkey.zig").Expr;
const stageable_diff = Expr{ .Regex = .{ .key = "diffEditorOriginalUri", .source = "^git:.*%22ref%22%3A%22~%22%7D$", .flags = "" } };
const stageable_quick_diff = Expr{ .Regex = .{ .key = "originalResource", .source = "^git:.*%22ref%22%3A%22%22%7D$", .flags = "" } };
const git_enabled = Expr{ .Defined = "config.git.enabled" };
const git_available = Expr{ .Not = "git.missing" };
const git_repository_open = Expr{ .NotEquals = .{ .key = "gitOpenRepositoryCount", .value = .{ .string = "0" } } };
const quick_diff_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available, &stageable_quick_diff }) };
const not_operation = Expr{ .Not = "operationInProgress" };
const unstage_quick_diff_visible = Expr{ .False = {} };
const stageable_diff_palette = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available, &git_repository_open, &stageable_diff }) };
const git_command_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available, &git_repository_open }) };

pub const CommandContribution = struct {
    allocator: Allocator,
    model: *Model,
    io: std.Io,
    snapshot_io: std.Io,
    quick_input: *QuickInputService,
    configuration: *const IConfigurationService,
    editors: *const IEditorService,
    dialogs: *const dialogs.IDialogService,
    publish_arena: std.heap.ArenaAllocator,
    publish_root: ?[]const u8 = null,
    host: struct {
        context: *anyopaque,
        focus_editor: *const fn (*anyopaque) void,
        refresh_resources: *const fn (*anyopaque) void,
        did_run_operation: *const fn (*anyopaque) void,
        files_changed: *const fn (*anyopaque, []const FileChange) void,
        request_frame: *const fn (*anyopaque) void,
        report_status: *const fn (*anyopaque, []const u8) void,
        working_text: *const fn (*anyopaque, Allocator, []const u8) anyerror!?[]u8,
        has_diff: *const fn (*anyopaque, []const u8, []const u8, []const u8) bool,
        // Consumes the virtual source even when opening fails.
        open_snapshot: *const fn (*anyopaque, []const u8, SnapshotSource, []const u8, []const u8) anyerror!void,
        refresh: *const fn (*anyopaque) void,
        commit_input: *const fn (*anyopaque) void,
        selected_resource: *const fn (*anyopaque) ?*scm.ISCMResource,
        open_active_diff: *const fn (*anyopaque) anyerror!void,
    },

    pub fn commands(self: *CommandContribution) !Commands {
        return self.commandsFor(self.model.repository orelse return error.NoRepository);
    }

    /// One command instance targets a captured repository. All native
    /// resource and confirmation callbacks are resolved by the extension
    /// contribution; the window supplies only the service/focus boundary.
    pub fn commandsFor(self: *CommandContribution, repository: *repository_mod.Repository) Commands {
        return .{
            .allocator = self.allocator,
            .repository = repository,
            .configuration = self.configuration.*,
            .host = .{
                .context = self,
                .report_status = struct {
                    fn run(context: *anyopaque, message: []const u8) void {
                        const owner: *CommandContribution = @ptrCast(@alignCast(context));
                        owner.host.report_status(owner.host.context, message);
                    }
                }.run,
                .did_run_operation = struct {
                    fn run(context: *anyopaque) void {
                        const owner: *CommandContribution = @ptrCast(@alignCast(context));
                        owner.host.did_run_operation(owner.host.context);
                    }
                }.run,
                .resources = .{
                    .io = self.io,
                    .dialogs = self.dialogs.*,
                    .resolve_repository = struct {
                        fn run(context: *anyopaque, root: []const u8) ?*repository_mod.Repository {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            return owner.model.repositoryForRoot(root);
                        }
                    }.run,
                    .open_path = struct {
                        fn run(context: *anyopaque, path: []const u8) !void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            try owner.editors.openEditor(path, .{});
                        }
                    }.run,
                    .open_resource = struct {
                        fn run(context: *anyopaque, resource: std.Uri, label: []const u8) !void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            try owner.editors.requestOpenResourceUri(resource, label);
                        }
                    }.run,
                    .open_diff = struct {
                        fn run(context: *anyopaque, path: []const u8, left: git_mod.DiffRef, right: git_mod.DiffRef) !void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            try owner.openDiff(path, left, right);
                        }
                    }.run,
                    .open_ref_diff = struct {
                        fn run(context: *anyopaque, path: []const u8, original_path: ?[]const u8, left: ?[]const u8, right: []const u8, left_label: []const u8, right_label: []const u8) !void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            try owner.openRefDiff(path, original_path, left, right, left_label, right_label);
                        }
                    }.run,
                    .focus_editor = struct {
                        fn run(context: *anyopaque) void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            owner.host.focus_editor(owner.host.context);
                        }
                    }.run,
                    .refresh = struct {
                        fn run(context: *anyopaque) void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            owner.host.refresh_resources(owner.host.context);
                        }
                    }.run,
                    .files_changed = struct {
                        fn run(context: *anyopaque, changes: []const FileChange) void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            owner.host.files_changed(owner.host.context, changes);
                        }
                    }.run,
                    .request_frame = struct {
                        fn run(context: *anyopaque) void {
                            const owner: *CommandContribution = @ptrCast(@alignCast(context));
                            owner.host.request_frame(owner.host.context);
                        }
                    }.run,
                },
            },
        };
    }

    pub fn runResourceAction(self: *CommandContribution, action: scm.ResourceAction, resource: *scm.ISCMResource) void {
        const target = self.commands() catch |err| {
            self.status("Source Control action failed: {s}", .{@errorName(err)});
            return;
        };
        target.runResourceAction(action, resource) catch |err| self.status("Source Control action failed: {s}", .{@errorName(err)});
    }

    pub fn runBranchAction(self: *CommandContribution, action: scm.BranchAction) void {
        switch (action) {
            .publish => self.publish() catch |err| self.status("Publish failed: {s}", .{@errorName(err)}),
            .sync => self.sync(),
        }
    }

    /// `git.sync`: reproduce the upstream confirmation before pulling and
    /// pushing. `OK, Don't Show Again` persists `git.confirmSync=false`.
    pub fn sync(self: *CommandContribution) void {
        const repository = self.model.repository orelse return;
        const head = repository.repository.stateRef().head orelse return;
        const rebase = self.configBool("git.rebaseWhenSync", false);
        const read_only = if (head.upstream) |upstream| for (repository.repository.stateRef().remotes) |remote_entry| {
            if (std.mem.eql(u8, remote_entry.name, upstream.remote)) break remote_entry.is_read_only;
        } else false else false;
        if (!self.configBool("git.confirmSync", true) or head.upstream == null or read_only) {
            self.syncRepository(repository, rebase);
            return;
        }
        const upstream = head.upstream.?;
        const message = std.fmt.allocPrint(self.allocator, "This action will pull and push commits from and to \"{s}/{s}\".", .{ upstream.remote, upstream.name }) catch {
            self.status("Sync failed: out of memory", .{});
            return;
        };
        const root = self.allocator.dupe(u8, repository.root) catch {
            self.allocator.free(message);
            self.status("Sync failed: out of memory", .{});
            return;
        };
        const state = self.allocator.create(SyncConfirmation) catch {
            self.allocator.free(root);
            self.allocator.free(message);
            self.status("Sync failed: out of memory", .{});
            return;
        };
        state.* = .{ .contribution = self, .root = root, .message = message, .rebase = rebase };
        _ = self.dialogs.prompt(.{
            .message = message,
            .buttons = &.{ "OK", "OK, Don't Show Again", "Cancel" },
            .severity = .Warning,
        }, .{
            .context = state,
            .complete = SyncConfirmation.complete,
            .dispose = SyncConfirmation.dispose,
        }) catch |err| {
            SyncConfirmation.dispose(state);
            self.status("Sync failed: {s}", .{@errorName(err)});
            return;
        };
    }

    fn syncRepository(self: *CommandContribution, repository: *repository_mod.Repository, rebase: bool) void {
        self.commandsFor(repository).sync(rebase) catch |err| switch (err) {
            error.MaybeRebased => self.promptMaybeRebased(repository, rebase),
            else => self.status("Sync failed: {s}", .{@errorName(err)}),
        };
    }

    /// Upstream `checkIfMaybeRebased` warning: Always Pull persists
    /// `git.ignoreRebaseWarning`, Pull continues once and Don't Pull aborts.
    fn promptMaybeRebased(self: *CommandContribution, repository: *repository_mod.Repository, rebase: bool) void {
        if (self.dialogs.hasDialog()) return;
        const state = self.allocator.create(MaybeRebasedPrompt) catch return;
        const root = self.allocator.dupe(u8, repository.root) catch {
            self.allocator.destroy(state);
            return;
        };
        const head = repository.repository.stateRef().head;
        const message = if (head) |value| blk: {
            if (value.ref.name) |branch_name| {
                break :blk std.fmt.allocPrint(self.allocator, "It looks like the current branch \"{s}\" might have been rebased. Are you sure you still want to pull into it?", .{branch_name}) catch null;
            }
            break :blk null;
        } else null;
        const owned_message = message orelse self.allocator.dupe(u8, "It looks like the current branch might have been rebased. Are you sure you still want to pull into it?") catch {
            self.allocator.free(root);
            self.allocator.destroy(state);
            return;
        };
        state.* = .{ .contribution = self, .root = root, .message = owned_message, .rebase = rebase };
        _ = self.dialogs.prompt(.{
            .message = owned_message,
            .buttons = &.{ "Always Pull", "Pull", "Don't Pull" },
            .severity = .Warning,
        }, .{
            .context = state,
            .complete = MaybeRebasedPrompt.complete,
            .dispose = MaybeRebasedPrompt.dispose,
        }) catch |err| {
            MaybeRebasedPrompt.dispose(state);
            self.status("Sync failed: {s}", .{@errorName(err)});
        };
    }

    const MaybeRebasedPrompt = struct {
        contribution: *CommandContribution,
        root: []u8,
        message: []u8,
        rebase: bool,

        fn complete(context: *anyopaque, selected: ?usize) void {
            const self: *MaybeRebasedPrompt = @ptrCast(@alignCast(context));
            const choice = selected orelse return;
            if (choice == 2) return;
            if (choice == 0) {
                self.contribution.configuration.updateValue("git.ignoreRebaseWarning", .{ .bool = true }, .USER) catch |err| {
                    self.contribution.status("Could not update git.ignoreRebaseWarning: {s}", .{@errorName(err)});
                };
            }
            const repository = self.contribution.model.repositoryForRoot(self.root) orelse return;
            self.contribution.commandsFor(repository).resumeSync(self.rebase) catch |err| self.contribution.status("Sync failed: {s}", .{@errorName(err)});
        }

        fn dispose(context: *anyopaque) void {
            const self: *MaybeRebasedPrompt = @ptrCast(@alignCast(context));
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.free(self.message);
            self.contribution.allocator.destroy(self);
        }
    };

    fn configBool(self: *const CommandContribution, key: []const u8, default: bool) bool {
        return self.configuration.getBool(key, default);
    }

    fn configInteger(self: *const CommandContribution, key: []const u8, default: usize) usize {
        const value = self.configuration.getValue(key) orelse return default;
        return switch (value.*) {
            .integer => |integer| std.math.cast(usize, integer) orelse default,
            else => default,
        };
    }

    fn configString(self: *const CommandContribution, key: []const u8) ?[]const u8 {
        return self.configuration.getString(key);
    }

    /// Entry point for the SCM input box (upstream `CommandCenter.commit` and
    /// `smartCommit`). Dialogs continue asynchronously; the commit itself runs
    /// from the prompt result.
    pub fn commitMessage(self: *CommandContribution, message: []const u8, action: CommitAction) !void {
        const repository = self.model.repository orelse return error.NoRepository;
        const state = repository.repository.stateRef();
        const total = state.index_changes.len + state.working_tree_changes.len + state.untracked_changes.len;
        const no_staged = state.index_changes.len == 0;
        var request = Commands.CommitRequest{
            .action = action,
            .sign_commit = if (self.configBool("git.enableCommitSigning", false)) true else null,
            .sign_off = self.configBool("git.alwaysSignOff", false),
        };
        const smart_enabled = self.configBool("git.enableSmartCommit", false);
        if (action != .amend and total == 0) {
            self.promptEmptyCommit(repository, message, request);
            return;
        }
        if (no_staged and total > 0 and !smart_enabled and action != .amend) {
            if (!self.configBool("git.suggestSmartCommit", true)) return;
            self.promptSmartCommit(repository, message, request);
            return;
        }
        if (smart_enabled and no_staged) request.all = true;
        try self.commitNow(repository, message, request);
    }

    fn commitNow(self: *CommandContribution, repository: *repository_mod.Repository, message: []const u8, request: Commands.CommitRequest) !void {
        try self.commandsFor(repository).commit(message, request);
    }

    const CommitPromptKind = enum { empty, smart };

    /// Owned by a dialog; `complete` runs the commit and `dispose` frees it.
    const CommitPrompt = struct {
        contribution: *CommandContribution,
        root: []u8,
        message: []u8,
        request: Commands.CommitRequest,
        kind: CommitPromptKind,

        fn complete(context: *anyopaque, selected: ?usize) void {
            const self: *CommitPrompt = @ptrCast(@alignCast(context));
            const choice = selected orelse return;
            const contribution = self.contribution;
            switch (self.kind) {
                .empty => {
                    if (choice != 0) return;
                    var next = self.request;
                    next.empty = true;
                    const repository = contribution.model.repositoryForRoot(self.root) orelse return;
                    contribution.commitNow(repository, self.message, next) catch |err| contribution.status("Commit failed: {s}", .{@errorName(err)});
                },
                .smart => {
                    if (choice == 2) {
                        contribution.configuration.updateValue("git.suggestSmartCommit", .{ .bool = false }, .USER) catch |err| {
                            contribution.status("Could not update git.suggestSmartCommit: {s}", .{@errorName(err)});
                        };
                        return;
                    }
                    if (choice == 0) {
                        // Yes: stage all changes for this commit only.
                    } else if (choice == 1) {
                        // Always: persist smart commit.
                        contribution.configuration.updateValue("git.enableSmartCommit", .{ .bool = true }, .USER) catch |err| {
                            contribution.status("Could not update git.enableSmartCommit: {s}", .{@errorName(err)});
                        };
                    } else return;
                    var next = self.request;
                    next.all = true;
                    const repository = contribution.model.repositoryForRoot(self.root) orelse return;
                    contribution.commitNow(repository, self.message, next) catch |err| contribution.status("Commit failed: {s}", .{@errorName(err)});
                },
            }
        }

        fn dispose(context: *anyopaque) void {
            const self: *CommitPrompt = @ptrCast(@alignCast(context));
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.free(self.message);
            self.contribution.allocator.destroy(self);
        }
    };

    fn newCommitPrompt(self: *CommandContribution, kind: CommitPromptKind, repository: *repository_mod.Repository, message: []const u8, request: Commands.CommitRequest) ?*CommitPrompt {
        const state = self.allocator.create(CommitPrompt) catch return null;
        const root = self.allocator.dupe(u8, repository.root) catch {
            self.allocator.destroy(state);
            return null;
        };
        const message_copy = self.allocator.dupe(u8, message) catch {
            self.allocator.free(root);
            self.allocator.destroy(state);
            return null;
        };
        state.* = .{ .contribution = self, .root = root, .message = message_copy, .request = request, .kind = kind };
        return state;
    }

    fn promptEmptyCommit(self: *CommandContribution, repository: *repository_mod.Repository, message: []const u8, request: Commands.CommitRequest) void {
        if (self.dialogs.hasDialog()) return;
        const state = self.newCommitPrompt(.empty, repository, message, request) orelse {
            self.status("Commit failed: out of memory", .{});
            return;
        };
        _ = self.dialogs.prompt(.{
            .message = "There are no changes to commit.",
            .buttons = &.{"Create Empty Commit"},
            .severity = .Info,
        }, .{ .context = state, .complete = CommitPrompt.complete, .dispose = CommitPrompt.dispose }) catch |err| {
            CommitPrompt.dispose(state);
            self.status("Commit failed: {s}", .{@errorName(err)});
        };
    }

    fn promptSmartCommit(self: *CommandContribution, repository: *repository_mod.Repository, message: []const u8, request: Commands.CommitRequest) void {
        if (self.dialogs.hasDialog()) return;
        const state = self.newCommitPrompt(.smart, repository, message, request) orelse {
            self.status("Commit failed: out of memory", .{});
            return;
        };
        _ = self.dialogs.prompt(.{
            .message = "There are no staged changes to commit.\n\nWould you like to stage all your changes and commit them directly?",
            .buttons = &.{ "Yes", "Always", "Never" },
            .severity = .Warning,
        }, .{ .context = state, .complete = CommitPrompt.complete, .dispose = CommitPrompt.dispose }) catch |err| {
            CommitPrompt.dispose(state);
            self.status("Commit failed: {s}", .{@errorName(err)});
        };
    }

    const SyncConfirmation = struct {
        contribution: *CommandContribution,
        root: []u8,
        message: []u8,
        rebase: bool,

        fn complete(context: *anyopaque, selected: ?usize) void {
            const self: *SyncConfirmation = @ptrCast(@alignCast(context));
            const choice = selected orelse return;
            if (choice == 2) return;
            if (choice == 1) {
                self.contribution.configuration.updateValue("git.confirmSync", .{ .bool = false }, .USER_LOCAL) catch |err| {
                    self.contribution.status("Could not update git.confirmSync: {s}", .{@errorName(err)});
                };
            }
            const repository = self.contribution.model.repositoryForRoot(self.root) orelse return;
            self.contribution.syncRepository(repository, self.rebase);
        }

        fn dispose(context: *anyopaque) void {
            const self: *SyncConfirmation = @ptrCast(@alignCast(context));
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.free(self.message);
            self.contribution.allocator.destroy(self);
        }
    };

    const CheckoutKind = enum { local, remote, tag };

    /// Per-picker state: the ref item labels live in this arena until the
    /// picker hides, so opening another picker from an accepted item cannot
    /// invalidate the items of either picker.
    const CheckoutPresentation = struct {
        contribution: *CommandContribution,
        arena: std.heap.ArenaAllocator,
        root: []const u8,
        detached: bool,
    };

    const BranchFromPresentation = struct {
        contribution: *CommandContribution,
        arena: std.heap.ArenaAllocator,
        root: []const u8,
    };

    /// Owned by `quick_input.input`; the result handler frees it.
    const CreateBranchPrompt = struct {
        contribution: *CommandContribution,
        root: []u8,
        target: ?[]u8,
        prefix: []u8,
    };

    fn branchSortOrder(self: *const CommandContribution) git_mod.GitRefSort {
        const value = self.configString("git.branchSortOrder") orelse return .alphabetically;
        return std.meta.stringToEnum(git_mod.GitRefSort, value) orelse .alphabetically;
    }

    /// `git.checkout`: no treeish argument means the interactive branch/tag
    /// picker. Always targets the active repository.
    pub fn checkout(self: *CommandContribution) void {
        self.openCheckoutPicker(false) catch |err| self.status("Checkout failed: {s}", .{@errorName(err)});
    }

    /// `git.checkoutDetached`: the branch picker in detached mode.
    pub fn checkoutDetached(self: *CommandContribution) void {
        self.openCheckoutPicker(true) catch |err| self.status("Checkout failed: {s}", .{@errorName(err)});
    }

    /// `git.branch`: prompt for a branch name and create it from HEAD.
    pub fn branch(self: *CommandContribution) void {
        const repository = self.model.repository orelse return;
        self.promptCreateBranchName(repository.root, null, "");
    }

    /// `git.branchFrom`: pick a ref, then prompt for the branch name.
    pub fn branchFrom(self: *CommandContribution) void {
        const repository = self.model.repository orelse return;
        self.openBranchFromPicker(repository.root) catch |err| self.status("Create branch failed: {s}", .{@errorName(err)});
    }

    fn openCheckoutPicker(self: *CommandContribution, detached: bool) !void {
        const repository = self.model.repository orelse return error.NoRepository;
        const git = repository.git orelse return error.NoGit;
        if (self.quick_input.isVisible()) self.quick_input.hide();

        const state = try self.allocator.create(CheckoutPresentation);
        state.* = .{
            .contribution = self,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .root = "",
            .detached = detached,
        };
        errdefer destroyCheckoutPresentation(state);
        const arena = state.arena.allocator();
        state.root = try arena.dupe(u8, repository.root);

        const refs = try git.getRefs(arena, state.root, .{ .sort = self.branchSortOrder() }, git_mod.CancellationToken.None);
        const short_length = self.configInteger("git.commitShortHashLength", 7);

        var items = std.array_list.Managed(QuickPickItem).init(arena);
        if (!detached) {
            // Upstream CheckoutCommandItem labels (ThemeIcons become plain
            // glyphs). `alwaysShow` keeps the commands visible while a branch
            // name is typed so it can become the new branch name.
            try items.append(.{ .item = .{ .id = "command:create-branch", .label = "+ Create new branch...", .always_show = true } });
            try items.append(.{ .item = .{ .id = "command:create-branch-from", .label = "+ Create new branch from...", .always_show = true } });
            try items.append(.{ .item = .{ .id = "command:checkout-detached", .label = "\u{23CF} Checkout detached...", .always_show = true } });
        }
        for (self.checkoutKinds(detached)) |kind| {
            const typed = kind orelse continue;
            try self.appendCheckoutGroup(arena, &items, refs, typed, short_length, detached, repository);
        }
        const picks = try items.toOwnedSlice();
        try self.quick_input.showPick(picks, .{
            .placeholder = if (detached) "Select a branch to checkout in detached mode" else "Select a branch or tag to checkout",
            .cleanup = cleanupCheckoutPresentation,
            .cleanup_context = state,
        }, onCheckoutPick, state);
    }

    fn destroyCheckoutPresentation(state: *CheckoutPresentation) void {
        const allocator = state.contribution.allocator;
        state.arena.deinit();
        allocator.destroy(state);
    }

    fn cleanupCheckoutPresentation(context: *anyopaque) void {
        destroyCheckoutPresentation(@ptrCast(@alignCast(context)));
    }

    fn checkoutKinds(self: *const CommandContribution, detached: bool) [3]?CheckoutKind {
        var result = [_]?CheckoutKind{ null, null, null };
        const value = self.configuration.getValue("git.checkoutType") orelse return defaultCheckoutKinds(detached);
        var index: usize = 0;
        switch (value.*) {
            .string => |text| appendCheckoutKind(&result, &index, text),
            .array => |array| for (array.items) |item| {
                if (item == .string) appendCheckoutKind(&result, &index, item.string);
            },
            else => {},
        }
        if (index == 0) return defaultCheckoutKinds(detached);
        // Upstream removes tags from the detached-mode picker.
        if (detached) for (&result) |*kind| {
            if (kind.* == .tag) kind.* = null;
        };
        return result;
    }

    fn defaultCheckoutKinds(detached: bool) [3]?CheckoutKind {
        return if (detached) .{ .local, .remote, null } else .{ .local, .remote, .tag };
    }

    fn appendCheckoutKind(result: *[3]?CheckoutKind, index: *usize, value: []const u8) void {
        if (std.mem.eql(u8, value, "all")) {
            for ([_]CheckoutKind{ .local, .remote, .tag }) |kind| {
                if (index.* >= result.len) return;
                result[index.*] = kind;
                index.* += 1;
            }
            return;
        }
        const kind: CheckoutKind = if (std.mem.eql(u8, value, "local")) .local else if (std.mem.eql(u8, value, "remote")) .remote else if (std.mem.eql(u8, value, "tags")) .tag else return;
        for (result[0..index.*]) |existing| if (existing) |existing_kind| if (existing_kind == kind) return;
        if (index.* >= result.len) return;
        result[index.*] = kind;
        index.* += 1;
    }

    fn appendCheckoutGroup(
        _: *CommandContribution,
        arena: Allocator,
        items: *std.array_list.Managed(QuickPickItem),
        refs: []const git_mod.GitRef,
        kind: CheckoutKind,
        short_length: usize,
        detached: bool,
        protected_repository: ?*const repository_mod.Repository,
    ) !void {
        var first = true;
        for (refs) |ref| {
            const matches = switch (kind) {
                .local => ref.ref_type == .head,
                .remote => ref.ref_type == .remote_head,
                .tag => ref.ref_type == .tag,
            };
            const name = ref.name orelse continue;
            if (name.len == 0 or !matches) continue;
            if (kind == .remote and std.mem.eql(u8, name, "origin/HEAD")) continue;
            if (first) {
                try items.append(.{ .separator = .{ .label = switch (kind) {
                    .local => "branches",
                    .remote => "remote branches",
                    .tag => "tags",
                } } });
                first = false;
            }
            const glyph = if (kind == .local and protected_repository != null and protected_repository.?.isBranchNameProtected(name))
                statusbar_mod.glyph_lock
            else switch (kind) {
                .local => statusbar_mod.glyph_branch,
                .remote => statusbar_mod.glyph_remote,
                .tag => statusbar_mod.glyph_tag,
            };
            const description = switch (kind) {
                .local => try arena.dupe(u8, shortCommit(ref.commit, short_length)),
                .remote => try std.fmt.allocPrint(arena, "Remote branch at {s}", .{shortCommit(ref.commit, short_length)}),
                .tag => try std.fmt.allocPrint(arena, "Tag at {s}", .{shortCommit(ref.commit, short_length)}),
            };
            const id = if (detached)
                try std.fmt.allocPrint(arena, "ref:detached:{s}", .{ref.commit orelse name})
            else
                try std.fmt.allocPrint(arena, "ref:{s}:{s}", .{ @tagName(kind), name });
            try items.append(.{ .item = .{
                .id = id,
                .label = try std.fmt.allocPrint(arena, "{s} {s}", .{ glyph, name }),
                .description = description,
            } });
        }
    }

    fn shortCommit(ref_commit: ?[]const u8, length: usize) []const u8 {
        const value = ref_commit orelse return "";
        return value[0..@min(value.len, @max(length, 1))];
    }

    fn onCheckoutPick(context: *anyopaque, picker: *QuickPick) !void {
        const state: *CheckoutPresentation = @ptrCast(@alignCast(context));
        const self = state.contribution;
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        const id = item.id;
        if (std.mem.eql(u8, id, "command:create-branch")) {
            self.promptCreateBranchName(state.root, null, picker.value.items);
            return;
        }
        if (std.mem.eql(u8, id, "command:create-branch-from")) {
            self.openBranchFromPicker(state.root) catch |err| self.status("Create branch failed: {s}", .{@errorName(err)});
            return;
        }
        if (std.mem.eql(u8, id, "command:checkout-detached")) {
            self.openCheckoutPicker(true) catch |err| self.status("Checkout failed: {s}", .{@errorName(err)});
            return;
        }
        const repository = self.model.repositoryForRoot(state.root) orelse {
            self.status("Checkout failed: repository changed", .{});
            return;
        };
        if (std.mem.startsWith(u8, id, "ref:detached:")) {
            self.checkoutWithRecovery(repository, .detached, id["ref:detached:".len..]);
        } else if (std.mem.startsWith(u8, id, "ref:local:")) {
            self.checkoutWithRecovery(repository, .local, id["ref:local:".len..]);
        } else if (std.mem.startsWith(u8, id, "ref:remote:")) {
            self.checkoutWithRecovery(repository, .remote, id["ref:remote:".len..]);
        } else if (std.mem.startsWith(u8, id, "ref:tag:")) {
            self.checkoutWithRecovery(repository, .local, id["ref:tag:".len..]);
        }
    }

    /// Which upstream checkout item to rerun after the dirty-worktree
    /// recovery choice.
    const CheckoutVariant = enum { local, remote, detached };

    fn runCheckoutVariant(self: *CommandContribution, repository: *repository_mod.Repository, variant: CheckoutVariant, treeish: []const u8) !void {
        const repository_commands = self.commandsFor(repository);
        switch (variant) {
            .local => try repository_commands.checkout(treeish, .{}),
            .remote => try repository_commands.checkoutRemote(treeish),
            .detached => try repository_commands.checkoutDetached(treeish),
        }
    }

    /// Upstream catch of `GitErrorCodes.DirtyWorkTree` around `item.run` in
    /// the checkout command: prompt for stash, migrate or force.
    fn checkoutWithRecovery(self: *CommandContribution, repository: *repository_mod.Repository, variant: CheckoutVariant, treeish: []const u8) void {
        self.runCheckoutVariant(repository, variant, treeish) catch |err| switch (err) {
            error.DirtyWorkTree => self.promptDirtyWorktree(repository, variant, treeish),
            else => self.status("Checkout failed: {s}", .{@errorName(err)}),
        };
    }

    fn promptDirtyWorktree(self: *CommandContribution, repository: *repository_mod.Repository, variant: CheckoutVariant, treeish: []const u8) void {
        if (self.dialogs.hasDialog()) {
            self.status("Checkout recovery: another dialog is open", .{});
            return;
        }
        const state = self.allocator.create(DirtyWorktreeRecovery) catch return;
        const root = self.allocator.dupe(u8, repository.root) catch {
            self.allocator.destroy(state);
            return;
        };
        const treeish_copy = self.allocator.dupe(u8, treeish) catch {
            self.allocator.free(root);
            self.allocator.destroy(state);
            return;
        };
        state.* = .{ .contribution = self, .root = root, .treeish = treeish_copy, .variant = variant };
        _ = self.dialogs.prompt(.{
            .message = "Your local changes would be overwritten by checkout.",
            .buttons = &.{ "Stash & Checkout", "Migrate Changes", "Force Checkout" },
            .severity = .Warning,
        }, .{
            .context = state,
            .complete = DirtyWorktreeRecovery.complete,
            .dispose = DirtyWorktreeRecovery.dispose,
        }) catch |err| {
            DirtyWorktreeRecovery.dispose(state);
            self.status("Checkout failed: {s}", .{@errorName(err)});
        };
    }

    const DirtyWorktreeRecovery = struct {
        contribution: *CommandContribution,
        root: []u8,
        treeish: []u8,
        variant: CheckoutVariant,

        fn complete(context: *anyopaque, selected: ?usize) void {
            const self: *DirtyWorktreeRecovery = @ptrCast(@alignCast(context));
            const choice = selected orelse return;
            const repository = self.contribution.model.repositoryForRoot(self.root) orelse return;
            const repository_commands = self.contribution.commandsFor(repository);
            switch (choice) {
                2 => {
                    repository_commands.discardAllWorkingChanges() catch |err| {
                        self.contribution.status("Checkout failed: {s}", .{@errorName(err)});
                        return;
                    };
                    self.contribution.runCheckoutVariant(repository, self.variant, self.treeish) catch |err| {
                        self.contribution.status("Checkout failed: {s}", .{@errorName(err)});
                    };
                },
                0, 1 => {
                    repository_commands.stash(true) catch |err| {
                        self.contribution.status("Stash failed: {s}", .{@errorName(err)});
                        return;
                    };
                    self.contribution.runCheckoutVariant(repository, self.variant, self.treeish) catch |err| {
                        self.contribution.status("Checkout failed: {s}", .{@errorName(err)});
                        return;
                    };
                    if (choice == 1) {
                        repository_commands.stashPopLatest() catch |err| self.contribution.status("Stash pop failed: {s}", .{@errorName(err)});
                    }
                },
                else => {},
            }
        }

        fn dispose(context: *anyopaque) void {
            const self: *DirtyWorktreeRecovery = @ptrCast(@alignCast(context));
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.free(self.treeish);
            self.contribution.allocator.destroy(self);
        }
    };

    fn openBranchFromPicker(self: *CommandContribution, root: []const u8) !void {
        const repository = self.model.repositoryForRoot(root) orelse return error.RepositoryChanged;
        const git = repository.git orelse return error.NoGit;
        if (self.quick_input.isVisible()) self.quick_input.hide();

        const state = try self.allocator.create(BranchFromPresentation);
        state.* = .{
            .contribution = self,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .root = "",
        };
        errdefer destroyBranchFromPresentation(state);
        const arena = state.arena.allocator();
        state.root = try arena.dupe(u8, root);

        const refs = try git.getRefs(arena, state.root, .{ .sort = self.branchSortOrder() }, git_mod.CancellationToken.None);
        const short_length = self.configInteger("git.commitShortHashLength", 7);
        var items = std.array_list.Managed(QuickPickItem).init(arena);
        const head_commit = if (repository.repository.stateRef().head) |head| head.ref.commit else null;
        try items.append(.{ .item = .{
            .id = "ref:head",
            .label = "HEAD",
            .description = try arena.dupe(u8, shortCommit(head_commit, short_length)),
            .always_show = true,
        } });
        for (self.checkoutKinds(false)) |kind| {
            const typed = kind orelse continue;
            try self.appendCheckoutGroup(arena, &items, refs, typed, short_length, false, null);
        }
        const picks = try items.toOwnedSlice();
        try self.quick_input.showPick(picks, .{
            .placeholder = "Select a ref to create the branch from",
            .cleanup = cleanupBranchFromPresentation,
            .cleanup_context = state,
        }, onBranchFromPick, state);
    }

    fn destroyBranchFromPresentation(state: *BranchFromPresentation) void {
        const allocator = state.contribution.allocator;
        state.arena.deinit();
        allocator.destroy(state);
    }

    fn cleanupBranchFromPresentation(context: *anyopaque) void {
        destroyBranchFromPresentation(@ptrCast(@alignCast(context)));
    }

    fn onBranchFromPick(context: *anyopaque, picker: *QuickPick) !void {
        const state: *BranchFromPresentation = @ptrCast(@alignCast(context));
        const self = state.contribution;
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        const id = item.id;
        var target: ?[]const u8 = null;
        if (std.mem.startsWith(u8, id, "ref:local:")) {
            target = id["ref:local:".len..];
        } else if (std.mem.startsWith(u8, id, "ref:remote:")) {
            target = id["ref:remote:".len..];
        } else if (std.mem.startsWith(u8, id, "ref:tag:")) {
            target = id["ref:tag:".len..];
        }
        self.promptCreateBranchName(state.root, target, "");
    }

    fn promptCreateBranchName(self: *CommandContribution, root: []const u8, target: ?[]const u8, default_name: []const u8) void {
        const trimmed = std.mem.trim(u8, default_name, " \t\r\n");
        if (trimmed.len > 0) {
            self.createBranchFromName(root, target, trimmed) catch |err| self.status("Create branch failed: {s}", .{@errorName(err)});
            return;
        }
        const prefix = self.configString("git.branchPrefix") orelse "";
        const state = self.createBranchPrompt(root, target, prefix) catch {
            self.status("Create branch failed: out of memory", .{});
            return;
        };
        self.quick_input.input("Branch name", completeCreateBranchName, state) catch |err| {
            freeCreateBranchPrompt(state);
            self.status("Create branch failed: {s}", .{@errorName(err)});
        };
    }

    fn createBranchPrompt(self: *CommandContribution, root: []const u8, target: ?[]const u8, prefix: []const u8) !*CreateBranchPrompt {
        const state = try self.allocator.create(CreateBranchPrompt);
        errdefer self.allocator.destroy(state);
        const root_copy = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(root_copy);
        const prefix_copy = try self.allocator.dupe(u8, prefix);
        errdefer self.allocator.free(prefix_copy);
        var target_copy: ?[]u8 = null;
        errdefer if (target_copy) |value| self.allocator.free(value);
        if (target) |value| target_copy = try self.allocator.dupe(u8, value);
        state.* = .{ .contribution = self, .root = root_copy, .target = target_copy, .prefix = prefix_copy };
        return state;
    }

    fn freeCreateBranchPrompt(state: *CreateBranchPrompt) void {
        const allocator = state.contribution.allocator;
        allocator.free(state.root);
        if (state.target) |value| allocator.free(value);
        allocator.free(state.prefix);
        allocator.destroy(state);
    }

    fn completeCreateBranchName(context: *anyopaque, value: ?[]const u8) !void {
        const state: *CreateBranchPrompt = @ptrCast(@alignCast(context));
        defer freeCreateBranchPrompt(state);
        const typed = value orelse return;
        const self = state.contribution;
        var combined = std.array_list.Managed(u8).init(self.allocator);
        defer combined.deinit();
        try combined.appendSlice(state.prefix);
        try combined.appendSlice(typed);
        const trimmed = std.mem.trim(u8, combined.items, " \t\r\n");
        if (trimmed.len == 0) {
            self.status("Branch name is required", .{});
            return;
        }
        self.createBranchFromName(state.root, state.target, trimmed) catch |err| self.status("Create branch failed: {s}", .{@errorName(err)});
    }

    fn createBranchFromName(self: *CommandContribution, root: []const u8, target: ?[]const u8, raw: []const u8) !void {
        const repository = self.model.repositoryForRoot(root) orelse return error.RepositoryChanged;
        const whitespace_char = self.configString("git.branchWhitespaceChar") orelse "-";
        const name = try sanitizeBranchName(self.allocator, raw, whitespace_char);
        defer self.allocator.free(name);
        if (name.len == 0) return error.EmptyBranchName;
        const repository_commands = self.commandsFor(repository);
        try repository_commands.createBranch(name, true, target);
    }

    pub fn deinit(self: *CommandContribution) void {
        if (self.quick_input.handler_context == @as(*anyopaque, self)) self.quick_input.hide();
        self.publish_arena.deinit();
    }

    fn status(self: *CommandContribution, comptime fmt: []const u8, args: anytype) void {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, fmt, args) catch return;
        self.host.report_status(self.host.context, message);
    }

    /// Terminal snapshot refresh resolves the same Git refs again. Commit
    /// labels are display IDs rather than refs and cannot be re-resolved.
    pub fn refreshSnapshot(context: *anyopaque, path: []const u8, left_label: []const u8, right_label: []const u8) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        const left = refFromLabel(left_label) orelse return;
        const right = refFromLabel(right_label) orelse return;
        try self.openDiff(path, left, right);
    }

    fn refFromLabel(label: []const u8) ?git_mod.DiffRef {
        for ([_]git_mod.DiffRef{ .head, .index, .working, .empty }) |ref| {
            if (std.mem.eql(u8, label, ref.label())) return ref;
        }
        return null;
    }

    /// Resolve Git's original/modified resource contents, including the
    /// unsaved working editor when present, then ask the editor service to
    /// reveal or mount the diff input.
    pub fn openDiff(self: *CommandContribution, path: []const u8, left: git_mod.DiffRef, right: git_mod.DiffRef) !void {
        if (self.model.repository == null) return error.NoRepository;
        const left_label = left.label();
        const right_label = right.label();
        const working = if (left == .working or right == .working) try self.host.working_text(self.host.context, self.allocator, path) else null;
        defer if (working) |text| self.allocator.free(text);
        const source = try self.model.snapshotSource(self.snapshot_io, path, working, left, right, self.host.has_diff(self.host.context, path, left_label, right_label));
        try self.host.open_snapshot(self.host.context, path, source, left_label, right_label);
    }

    /// Open the Graph history source by its upstream source URI. The registered
    /// resolver owns the ordered resource set and its readiness lifecycle.
    pub fn openHistoryChanges(self: *CommandContribution, item: *const history.ISCMHistoryItem, _: []const history.ISCMHistoryItemChange, revision: []const u8) !void {
        const repository = self.model.repository orelse return error.NoRepository;
        const parent = if (item.parent_ids.len != 0) item.parent_ids[0] else null;
        const display = if (std.mem.eql(u8, revision, item.id)) item.display_id orelse item.id else revision[0..@min(revision.len, 7)];
        const source_uri = try history_source.getMultiDiffSourceUri(self.allocator, repository.root, .{
            .repositoryId = repository.id,
            .historyItemId = revision,
            .historyItemParentId = parent,
            .historyItemDisplayId = display,
        });
        defer self.allocator.free(source_uri);
        const label = try std.fmt.allocPrint(self.allocator, "{s} - {s}", .{ display, item.subject });
        defer self.allocator.free(label);
        try self.editors.openMultiDiffSource(source_uri, label);
    }

    pub fn openRefDiff(self: *CommandContribution, path: []const u8, original_path: ?[]const u8, left: ?[]const u8, right: []const u8, left_label: []const u8, right_label: []const u8) !void {
        const source = try self.model.revisionSnapshotSource(self.snapshot_io, path, original_path, left, right);
        try self.host.open_snapshot(self.host.context, path, source, left_label, right_label);
    }

    fn diffStageHunkOrSelection(context: *anyopaque, _: ServicesAccessor, argument: CommandArgument) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        const changes = argument.as(HunkContext) orelse return error.InvalidArgument;
        if (!std.mem.eql(u8, changes.modifiedUri.scheme, "file")) return;
        var temporary = std.heap.ArenaAllocator.init(self.allocator);
        defer temporary.deinit();
        const path = try @import("../../../vs/base/common/stdUri.zig").fsPath(changes.modifiedUri, temporary.allocator());
        const provider = self.model.getRepository(path) orelse return error.NoRepository;
        const encoding = @import("../../../vs/workbench/services/textfile/common/encoding.zig").Encoding;
        try provider.stage(path, changes.originalWithModifiedChanges, std.meta.stringToEnum(encoding, changes.modifiedEncoding) orelse return error.InvalidEncoding);
        self.host.refresh_resources(self.host.context);
        // Resolve ref "~" again and refresh the same open diff input. A
        // live modified document is retained by the editor service.
        try self.openDiff(path, .index, .working);
    }

    fn diffStageHunkAtCursor(_: *anyopaque, accessor: ServicesAccessor) !void {
        const service = @import("../../../vs/editor/browser/services/codeEditorService.zig");
        const diff = (try accessor.get(service.code_editor_service_id)).getFocusedDiffEditor() orelse return;
        try diff.runGutterHunk("git.diff.stageHunk");
    }

    fn diffStageWithoutContext(_: *anyopaque, _: ServicesAccessor) !void {}

    fn gitRef(allocator: Allocator, uri: std.Uri) !?[]const u8 {
        if (!std.mem.eql(u8, uri.scheme, "git")) return null;
        const query = (uri.query orelse return null).toRawMaybeAlloc(allocator) catch return null;
        const value = std.json.parseFromSliceLeaky(struct { ref: []const u8 }, allocator, query, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
        return value.ref;
    }

    fn quickDiffChange(comptime operation: enum { stage, revert, unstage }) platform_actions.ActionRunWithArgument {
        return struct {
            fn run(context: *anyopaque, _: ServicesAccessor, argument: CommandArgument) !void {
                const self: *CommandContribution = @ptrCast(@alignCast(context));
                const changes = argument.as(QuickDiffActionContext) orelse return error.InvalidArgument;
                if (!std.mem.eql(u8, changes.modifiedUri.scheme, "file") or changes.index >= changes.changes.len) return;
                var temp = std.heap.ArenaAllocator.init(self.allocator);
                defer temp.deinit();
                const a = temp.allocator();
                const ref = (try gitRef(a, changes.originalUri)) orelse return;
                if (operation != .unstage and ref.len != 0 and !std.mem.eql(u8, ref, "~")) return;
                const editor = changes.modified_editor;
                const path = try @import("../../../vs/base/common/stdUri.zig").fsPath(changes.modifiedUri, a);
                const provider = self.model.getRepository(path) orelse return error.NoRepository;
                const selected = changes.changes[changes.index];
                switch (operation) {
                    .stage => {
                        const text = try staging.applyLineChanges(a, changes.original_model, editor.model, &.{selected});
                        try provider.stage(path, text, std.meta.stringToEnum(@import("../../../vs/workbench/services/textfile/common/encoding.zig").Encoding, editor.getEncoding()) orelse .utf8);
                    },
                    .revert => {
                        if (editor.isReadOnly()) return error.ReadOnly;
                        var remaining: std.ArrayList(staging.LineChange) = .empty;
                        try remaining.appendSlice(a, changes.changes[0..changes.index]);
                        try remaining.appendSlice(a, changes.changes[changes.index + 1 ..]);
                        const text = try staging.applyLineChanges(a, changes.original_model, editor.model, remaining.items);
                        const scroll = editor.scrollTop();
                        editor.beginUndoGroup();
                        {
                            defer editor.endUndoGroup();
                            try editor.applyTextEdits(&.{.{ .range = editor.model.getFullModelRange(), .text = text }}, &.{});
                        }
                        try editor.save();
                        _ = editor.setScrollTop(scroll);
                    },
                    .unstage => {
                        if (!std.mem.eql(u8, ref, "HEAD")) return;
                        var working_provider: ?[]const u8 = null;
                        for (changes.baselines) |baseline| {
                            const resource = baseline.original.resource_uri;
                            const baseline_ref = (try gitRef(a, std.Uri.parse(resource) catch continue)) orelse continue;
                            if (baseline_ref.len == 0 or std.mem.eql(u8, baseline_ref, "~")) {
                                working_provider = baseline.id;
                                break;
                            }
                        }
                        const working = working_provider orelse return;
                        var inverted: std.ArrayList(staging.LineChange) = .empty;
                        try inverted.append(a, staging.invertLineChange(selected));
                        for (changes.all_changes) |change| {
                            if (std.mem.eql(u8, change.provider_id, working)) try inverted.append(a, staging.invertLineChange(change.change));
                        }
                        std.mem.sort(staging.LineChange, inverted.items, {}, staging.compareLineChanges);
                        const text = try staging.applyLineChanges(a, editor.model, changes.original_model, inverted.items);
                        try provider.stage(path, text, std.meta.stringToEnum(@import("../../../vs/workbench/services/textfile/common/encoding.zig").Encoding, editor.getEncoding()) orelse .utf8);
                    },
                }
                if (operation != .unstage) try editor.setCursorPosition(.init(@min(selected.modifiedStartLineNumber +| 1, editor.model.getLineCount()), 1));
                self.host.refresh_resources(self.host.context);
            }
        }.run;
    }

    pub fn multiDiffGroupCommandId(group: *const scm.ISCMResourceGroup) ?[]const u8 {
        if (!std.mem.eql(u8, group.provider.provider_id, "git")) return null;
        if (std.mem.eql(u8, group.id, "index")) return "git.viewStagedChanges";
        if (std.mem.eql(u8, group.id, "working")) return "git.viewChanges";
        return null;
    }

    fn viewResourceGroupChanges(self: *CommandContribution, group_id: []const u8, resource_group: ?*const scm.ISCMResourceGroup) !void {
        const repository = if (resource_group) |group| blk: {
            if (!std.mem.eql(u8, group.provider.provider_id, "git") or !std.mem.eql(u8, group.id, group_id)) return error.InvalidScmResource;
            break :blk self.model.repositoryForRoot(group.provider.root_path orelse return error.NoRepository) orelse return error.NoRepository;
        } else if (self.host.selected_resource(self.host.context)) |resource|
            self.model.getRepository(resource.source_path) orelse self.model.repository orelse return error.NoRepository
        else
            self.model.repository orelse return error.NoRepository;
        const group = for (repository.interface().groups()) |candidate| {
            if (std.mem.eql(u8, candidate.id, group_id)) break candidate;
        } else return;
        if (group.resources().len == 0) {
            self.host.report_status(self.host.context, if (std.mem.eql(u8, group_id, "index")) "The repository does not have any staged changes." else "The repository does not have any changes.");
            return;
        }
        const title = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ repository.interface().label, group.label });
        defer self.allocator.free(title);
        const uri = try @import("uri.zig").fileUriString(self.allocator, repository.root);
        defer self.allocator.free(uri);
        const action = @import("../../../vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig").OpenScmGroupAction;
        try action.openMultiFileDiffEditor(self.allocator, self.editors.*, .{ .title = title, .repositoryUri = try std.Uri.parse(uri), .resourceGroupId = group.id });
    }

    fn viewChanges(context: *anyopaque, _: ServicesAccessor) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        try self.viewResourceGroupChanges("working", null);
    }
    fn viewStagedChanges(context: *anyopaque, _: ServicesAccessor) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        try self.viewResourceGroupChanges("index", null);
    }

    fn viewChangesForGroup(context: *anyopaque, _: ServicesAccessor, argument: CommandArgument) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        try self.viewResourceGroupChanges("working", argument.as(scm.ISCMResourceGroup) orelse return error.InvalidArgument);
    }

    fn viewStagedChangesForGroup(context: *anyopaque, _: ServicesAccessor, argument: CommandArgument) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        try self.viewResourceGroupChanges("index", argument.as(scm.ISCMResourceGroup) orelse return error.InvalidArgument);
    }

    const view_changes_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available }) };
    const working_group = Expr{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = "working" } } };
    const staged_group = Expr{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = "index" } } };
    const git_provider = Expr{ .Equals = .{ .key = "scmProvider", .value = .{ .string = "git" } } };
    const working_group_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_provider, &working_group }) };
    const staged_group_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_provider, &staged_group }) };

    pub fn multiDiffActions(self: *CommandContribution) [2]platform_actions.Action2 {
        return .{
            .{
                .command = .{ .id = "git.viewChanges", .title = "View Changes", .category = "Git", .icon = "diff-multiple", .precondition = &not_operation },
                .menus = &.{
                    .{ .id = platform_actions.menu_ids.CommandPalette, .when = &view_changes_visible },
                    .{ .id = platform_actions.menu_ids.SCMResourceGroupContext, .group = "inline", .order = 1, .when = &working_group_visible },
                },
                .context = self,
                .run_fn = viewChanges,
                .run_with_argument_fn = viewChangesForGroup,
            },
            .{
                .command = .{ .id = "git.viewStagedChanges", .title = "View Staged Changes", .category = "Git", .icon = "diff-multiple", .precondition = &not_operation },
                .menus = &.{
                    .{ .id = platform_actions.menu_ids.CommandPalette, .when = &view_changes_visible },
                    .{ .id = platform_actions.menu_ids.SCMResourceGroupContext, .group = "inline", .order = 1, .when = &staged_group_visible },
                },
                .context = self,
                .run_fn = viewStagedChanges,
                .run_with_argument_fn = viewStagedChangesForGroup,
            },
        };
    }

    pub fn diffActions(self: *CommandContribution) [5]platform_actions.Action2 {
        return .{
            .{
                .command = .{ .id = "git.diff.stageHunk", .title = "Stage Block", .category = "Git", .icon = "plus", .precondition = &stageable_diff_palette },
                .f1 = true,
                .menus = &.{.{ .id = platform_actions.menu_ids.DiffEditorHunkToolbar, .group = "primary", .order = 10, .when = &stageable_diff, .omit_precondition = true }},
                .context = self,
                .run_fn = diffStageHunkAtCursor,
                .run_with_argument_fn = diffStageHunkOrSelection,
            },
            .{
                .command = .{ .id = "git.diff.stageSelection", .title = "Stage Selection", .category = "Git", .icon = "plus", .precondition = &stageable_diff_palette },
                .f1 = true,
                .menus = &.{.{ .id = platform_actions.menu_ids.DiffEditorSelectionToolbar, .group = "primary", .order = 10, .when = &stageable_diff, .omit_precondition = true }},
                .context = self,
                .run_fn = diffStageWithoutContext,
                .run_with_argument_fn = diffStageHunkOrSelection,
            },
            .{
                .command = .{ .id = "git.stageChange", .title = "Stage Change", .category = "Git", .icon = "add", .precondition = &not_operation },
                .menus = &.{.{ .id = platform_actions.menu_ids.SCMChangeContext, .when = &quick_diff_visible }},
                .context = self,
                .run_fn = diffStageWithoutContext,
                .run_with_argument_fn = quickDiffChange(.stage),
            },
            .{
                .command = .{ .id = "git.revertChange", .title = "Revert Change", .category = "Git", .icon = "discard", .precondition = &not_operation },
                .menus = &.{.{ .id = platform_actions.menu_ids.SCMChangeContext, .when = &quick_diff_visible }},
                .context = self,
                .run_fn = diffStageWithoutContext,
                .run_with_argument_fn = quickDiffChange(.revert),
            },
            .{
                .command = .{ .id = "git.unstageChange", .title = "Unstage Change", .category = "Git", .icon = "remove", .precondition = &not_operation },
                .menus = &.{.{ .id = platform_actions.menu_ids.SCMChangeContext, .when = &unstage_quick_diff_visible }},
                .context = self,
                .run_fn = diffStageWithoutContext,
                .run_with_argument_fn = quickDiffChange(.unstage),
            },
        };
    }

    pub fn runRemoteAction(self: *CommandContribution, action: git_mod.Git.RemoteAction, remote: ?[]const u8) !void {
        const repository = self.model.repository orelse return error.NoRepository;
        try self.commandsFor(repository).remote(action, remote);
    }

    pub fn runRemoteCommand(self: *CommandContribution, comptime action: git_mod.Git.RemoteAction) void {
        self.runRemoteAction(action, null) catch |err| switch (action) {
            .fetch => self.status("Fetch failed: {s}", .{@errorName(err)}),
            .pull => self.status("Pull failed: {s}", .{@errorName(err)}),
            .push => self.status("Push failed: {s}", .{@errorName(err)}),
            .publish => self.status("Publish failed: {s}", .{@errorName(err)}),
        };
    }

    pub fn publish(self: *CommandContribution) !void {
        const provider = self.model.repository orelse return;
        if (self.quick_input.isVisible()) self.quick_input.hide();
        _ = self.publish_arena.reset(.retain_capacity);
        const arena = self.publish_arena.allocator();
        const remotes = provider.repository.stateRef().remotes;
        var items: std.ArrayList(QuickPickItem) = .empty;
        for (remotes) |remote| {
            if (remote.is_read_only) continue;
            const name = try arena.dupe(u8, remote.name);
            try items.append(arena, .{ .item = .{ .id = name, .label = name } });
        }
        if (items.items.len == 0) {
            self.status("No remote to publish to", .{});
            return;
        }
        self.publish_root = try arena.dupe(u8, provider.root);
        errdefer self.publish_root = null;
        try self.quick_input.showPick(items.items, .{
            .placeholder = "Select a Remote to Publish the Branch",
            .cleanup = cleanupPublish,
            .cleanup_context = self,
        }, onPublishPick, self);
    }

    fn cleanupPublish(context: *anyopaque) void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        self.publish_root = null;
    }

    fn onPublishPick(context: *anyopaque, picker: *QuickPick) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        const repository = self.model.repository orelse return;
        const root = self.publish_root orelse return;
        if (!std.mem.eql(u8, root, repository.root)) return;
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        self.runRemoteAction(.publish, item.id) catch |err| self.status("Publish failed: {s}", .{@errorName(err)});
    }

    fn refresh(self: *CommandContribution) !void {
        self.host.refresh(self.host.context);
    }

    fn commit(self: *CommandContribution) !void {
        self.host.commit_input(self.host.context);
    }

    fn remoteCommand(self: *CommandContribution, comptime action: git_mod.Git.RemoteAction) !void {
        self.runRemoteCommand(action);
    }

    fn openChange(self: *CommandContribution) !void {
        const resource = self.host.selected_resource(self.host.context) orelse return;
        try resource.open(false);
    }

    fn openFile(self: *CommandContribution) !void {
        try self.host.open_active_diff(self.host.context);
    }

    fn actionDescriptor(self: *CommandContribution, id: []const u8, title: []const u8, comptime run: anytype, comptime args: anytype) platform_actions.Action2 {
        return .{
            .command = .{ .id = id, .title = title, .category = "Source Control" },
            .f1 = true,
            .context = self,
            .run_fn = struct {
                fn invoke(context: *anyopaque, _: ServicesAccessor) !void {
                    const contribution: *CommandContribution = @ptrCast(@alignCast(context));
                    try @call(.auto, run, .{contribution} ++ args);
                }
            }.invoke,
        };
    }

    fn visibleActionDescriptor(self: *CommandContribution, id: []const u8, title: []const u8, comptime run: anytype) platform_actions.Action2 {
        var action = self.actionDescriptor(id, title, run, .{});
        action.command.category = "Git";
        action.command.precondition = &git_command_visible;
        return action;
    }

    fn checkoutAction(self: *CommandContribution) !void {
        self.checkout();
    }

    fn checkoutDetachedAction(self: *CommandContribution) !void {
        self.checkoutDetached();
    }

    fn branchAction(self: *CommandContribution) !void {
        self.branch();
    }

    fn branchFromAction(self: *CommandContribution) !void {
        self.branchFrom();
    }

    fn syncAction(self: *CommandContribution) !void {
        self.sync();
    }

    pub fn checkoutActions(self: *CommandContribution) [4]platform_actions.Action2 {
        return .{
            self.visibleActionDescriptor("git.checkout", "Checkout to...", checkoutAction),
            self.visibleActionDescriptor("git.checkoutDetached", "Checkout to (Detached)...", checkoutDetachedAction),
            self.visibleActionDescriptor("git.branch", "Create Branch...", branchAction),
            self.visibleActionDescriptor("git.branchFrom", "Create Branch From...", branchFromAction),
        };
    }

    pub fn refreshActions(self: *CommandContribution) [2]platform_actions.Action2 {
        return .{
            self.actionDescriptor("git.refresh", "Refresh", refresh, .{}),
            self.actionDescriptor("git.commit", "Commit", commit, .{}),
        };
    }

    pub fn remoteActions(self: *CommandContribution) [5]platform_actions.Action2 {
        return .{
            self.actionDescriptor("git.fetchAll", "Fetch From All Remotes", remoteCommand, .{git_mod.Git.RemoteAction.fetch}),
            self.actionDescriptor("git.pullRef", "Pull", remoteCommand, .{git_mod.Git.RemoteAction.pull}),
            self.actionDescriptor("git.pushRef", "Push", remoteCommand, .{git_mod.Git.RemoteAction.push}),
            self.actionDescriptor("git.publish", "Publish Branch", publish, .{}),
            self.visibleActionDescriptor("git.sync", "Sync", syncAction),
        };
    }

    pub fn openActions(self: *CommandContribution) [2]platform_actions.Action2 {
        return .{
            self.actionDescriptor("git.openChange", "Open Change", openChange, .{}),
            self.actionDescriptor("git.openFile", "Open File", openFile, .{}),
        };
    }
};

/// Port of `sanitizeBranchName` from commands.ts. Upstream runs a global
/// JavaScript regular expression that replaces each match with
/// `whitespaceChar`; this port applies the same replacements in one pass.
pub fn sanitizeBranchName(allocator: Allocator, name: []const u8, whitespace_char: []const u8) ![]u8 {
    const replacement: []const u8 = if (whitespace_char.len > 0) whitespace_char else "-";
    var trimmed = std.mem.trim(u8, name, " \t\r\n");
    while (trimmed.len > 0 and trimmed[0] == '-') trimmed = trimmed[1..];
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < trimmed.len) {
        const rest = trimmed[index..];
        if (std.mem.startsWith(u8, rest, "/.")) {
            try out.appendSlice(replacement);
            index += 2;
        } else if (std.mem.startsWith(u8, rest, "..")) {
            try out.appendSlice(replacement);
            index += 2;
        } else if (std.mem.startsWith(u8, rest, ".lock/")) {
            try out.appendSlice(replacement);
            index += ".lock/".len;
        } else if (std.mem.eql(u8, rest, ".lock")) {
            try out.appendSlice(replacement);
            index += ".lock".len;
        } else if (rest.len == 1 and (rest[0] == '/' or rest[0] == '.' or rest[0] == ']')) {
            try out.appendSlice(replacement);
            index += 1;
        } else if (index == 0 and rest[0] == '.') {
            try out.appendSlice(replacement);
            index += 1;
        } else if (std.ascii.isWhitespace(rest[0]) or rest[0] == '~' or rest[0] == '^' or rest[0] == ':' or rest[0] == '\\' or rest[0] == '*' or rest[0] == '[') {
            try out.appendSlice(replacement);
            index += 1;
        } else {
            try out.append(rest[0]);
            index += 1;
        }
    }
    return out.toOwnedSlice();
}

test "sanitizeBranchName: upstream replacements" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "feature/x", .expected = "feature/x" },
        .{ .input = "my branch", .expected = "my-branch" },
        .{ .input = "-bad", .expected = "bad" },
        .{ .input = "a..b", .expected = "a-b" },
        .{ .input = "a/.b", .expected = "a-b" },
        .{ .input = "a/b/", .expected = "a/b-" },
        .{ .input = "x.lock", .expected = "x-" },
        .{ .input = "x.lock/y", .expected = "x-y" },
        .{ .input = "a.", .expected = "a-" },
        .{ .input = "a[", .expected = "a-" },
        .{ .input = "a]", .expected = "a-" },
        .{ .input = "a[b", .expected = "a-b" },
        .{ .input = "a]b", .expected = "a]b" },
        .{ .input = ".hidden", .expected = "-hidden" },
        .{ .input = "a~b^c:d", .expected = "a-b-c-d" },
        .{ .input = "", .expected = "" },
    };
    for (cases) |case| {
        const result = try sanitizeBranchName(allocator, case.input, "-");
        defer allocator.free(result);
        try std.testing.expectEqualStrings(case.expected, result);
    }
}
