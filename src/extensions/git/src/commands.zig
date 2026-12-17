// Port of the native commit, resource, checkout, sync and publish command subset
// of vscode/extensions/git/src/commands.ts. The smart-commit, empty-commit and
// signing settings follow upstream. Blocking checkout, branch, stash, commit,
// sync and remote commands are dispatched through the repository's operation
// runner (`operation.zig`: OperationManager + WorkerIo worker + FIFO), so the
// window thread only builds the request and handles the completion. Commands
// own their captured paths and report results to the status and
// repository-refresh boundary; there is no Workbench dependency. Branch
// protection providers contributed through the Git extension API are not
// bridged. Terminal comparisons borrow EditorOpening to snapshot a live
// working document before the worker reads the two revision sources.
const std = @import("std");
const support_sort = @import("../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const repository_mod = @import("repository.zig");
const git_mod = @import("git.zig");
const IConfigurationService = @import("../../../vs/platform/configuration/common/configuration.zig").IConfigurationService;
const ConfigurationTarget = @import("../../../vs/platform/configuration/common/configuration.zig").ConfigurationTarget;
const IStatusbarService = @import("../../../vs/workbench/services/statusbar/browser/statusbar.zig").IStatusbarService;
const EditorOpening = @import("../../../vs/workbench/services/editor/browser/editorService.zig").EditorOpening;
const IEditorService = @import("../../../vs/workbench/services/editor/common/editorService.zig").IEditorService;

const statusbar_mod = @import("statusbar.zig");
const operation_mod = @import("operation.zig");
const scm = @import("../../../vs/workbench/contrib/scm/common/scm.zig");
const CommitAction = enum { commit, amend, push, sync };
const dialogs = @import("../../../vs/platform/dialogs/common/dialogs.zig");
const FileChange = @import("../../../vs/platform/files/common/files.zig").FileChange;

pub const Commands = struct {
    allocator: Allocator,
    repository: *repository_mod.Repository,
    configuration: ?IConfigurationService,
    statusbar: IStatusbarService,
    host: Host,

    pub const Host = struct {
        context: *anyopaque,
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

    /// Native Git commands own the resource-group and rename-path decisions.
    /// This is the single-resource subset of stage, unstage, open and clean.
    pub fn runResourceAction(self: Commands, action: scm.ResourceAction, resource: *const scm.ISCMResource) !void {
        const host = self.host.resources orelse return error.ResourceActionsUnavailable;
        const group = resource.resource_group;
        if (!std.mem.eql(u8, group.provider.provider_id, "git")) return error.InvalidScmResource;
        if (resource.execute_command_fn) |execute| {
            switch (action) {
                .stage => return execute(resource.context, "git.stage"),
                .unstage => return execute(resource.context, "git.unstage"),
                .discard => return execute(resource.context, "git.clean"),
                .open_file => if (!resource.decorations.strike_through) {
                    try host.open_path(self.host.context, resource.source_path);
                    return host.focus_editor(self.host.context);
                },
                .open_change => {},
            }
            const original = resource.multi_diff_original_uri;
            if (std.mem.eql(u8, group.id, "index")) {
                if (original) |encoded| {
                    var scratch = std.heap.ArenaAllocator.init(self.allocator);
                    defer scratch.deinit();
                    const params = try @import("uri.zig").fromGitUri(scratch.allocator(), try std.Uri.parse(encoded));
                    if (!std.mem.eql(u8, params.path, resource.source_path)) {
                        return host.open_ref_diff(self.host.context, resource.source_path, params.path, "HEAD", "", "HEAD", "Index");
                    }
                }
                return host.open_diff(self.host.context, resource.source_path, .head, .index);
            }
            if (std.mem.eql(u8, group.id, "workingTree") or std.mem.eql(u8, group.id, "untracked")) {
                return host.open_diff(self.host.context, resource.source_path, if (original == null) .empty else .index, .working);
            }
            return resource.open(false);
        }
        const provider = host.resolve_repository(self.host.context, group.provider.root_path orelse return error.NoRepository) orelse return error.NoRepository;
        if (provider.interface() != group.provider) return error.InvalidScmResource;
        for (&provider.groups) |*candidate| {
            if (!std.mem.eql(u8, candidate.id, group.id)) continue;
            for (candidate.resources.items) |item| {
                if (std.mem.eql(u8, item.absolute_path, resource.source_path)) return self.runGitResourceAction(action, item);
            }
        }
        return error.InvalidScmResource;
    }

    pub fn openResource(self: Commands, resource: *repository_mod.GitScmResource) !void {
        try self.runGitResourceAction(resource.resolveDefaultCommand(), resource);
    }

    fn runGitResourceAction(self: Commands, action: scm.ResourceAction, git_resource: *repository_mod.GitScmResource) !void {
        const host = self.host.resources orelse return error.ResourceActionsUnavailable;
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
        pending.* = .{ .allocator = self.allocator, .host = self.host, .statusbar = self.statusbar, .root = root, .path = path, .untracked = untracked };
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
        statusbar: IStatusbarService,
        root: []u8,
        path: []u8,
        untracked: bool,

        fn complete(context: *anyopaque, result: dialogs.IConfirmationResult) void {
            const self: *DiscardConfirmation = @ptrCast(@alignCast(context));
            if (!result.confirmed) return;
            self.resolve() catch |err| {
                var buffer: [256]u8 = undefined;
                self.statusbar.showHint(std.fmt.bufPrint(&buffer, "Discard failed: {s}", .{@errorName(err)}) catch "Discard failed");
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
            // File listeners can close the repository before this returns.
            defer if (host.resolve_repository(context, self.root)) |current| {
                if (std.mem.eql(u8, current.root, self.root)) current.updateModelState();
            };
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

    /// Upstream `CommitOptions` subset applied by the repository's commit operation.
    pub const CommitRequest = struct {
        action: CommitAction = .commit,
        /// Smart commit: stage all working-tree and untracked changes.
        all: bool = false,
        sign_commit: ?bool = null,
        sign_off: bool = false,
        empty: bool = false,
    };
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
// The terminal command adapters are registered with the workbench. Wait for
// the Git extension to publish gitOpenRepositoryCount (main.ts) before
// exposing them, including in a window with no extension host.
const git_activated = Expr{ .Defined = "gitOpenRepositoryCount" };
const git_present = Expr{ .Not = "git.missing" };
const git_available = Expr{ .And = @constCast(&[_]*const Expr{ &git_activated, &git_present }) };
const can_init = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available, &.{ .NotEquals = .{ .key = "remoteName", .value = .{ .string = "codespaces" } } } }) };
const git_repository_open = Expr{ .NotEquals = .{ .key = "gitOpenRepositoryCount", .value = .{ .string = "0" } } };
const quick_diff_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available, &stageable_quick_diff }) };
const not_operation = Expr{ .Not = "operationInProgress" };
const operation_running = Expr{ .Equals = .{ .key = "operationInProgress", .value = .{ .boolean = true } } };
const unstage_quick_diff_visible = Expr{ .False = {} };
const stageable_diff_palette = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available, &git_repository_open, &stageable_diff }) };
const git_command_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_enabled, &git_available, &git_repository_open }) };

const merge_active = Expr{ .And = @constCast(&[_]*const Expr{ &git_command_visible, &.{ .Equals = .{ .key = "gitMergeInProgress", .value = .{ .boolean = true } } } }) };
const rebase_active = Expr{ .And = @constCast(&[_]*const Expr{ &git_command_visible, &.{ .Equals = .{ .key = "gitRebaseInProgress", .value = .{ .boolean = true } } } }) };
const unstage_ranges_palette = Expr{ .And = @constCast(&[_]*const Expr{ &git_command_visible, &.{ .Equals = .{ .key = "resourceScheme", .value = .{ .string = "git" } } } }) };
const unstage_ranges_editor = Expr{ .And = @constCast(&[_]*const Expr{ &unstage_ranges_palette, &.{ .Defined = "isInDiffEditor" }, &.{ .Defined = "isInDiffRightEditor" }, &.{ .Not = "isEmbeddedDiffEditor" } }) };
const unstage_ranges_title = Expr{ .And = @constCast(&[_]*const Expr{ &unstage_ranges_editor, &.{ .Not = "isSessionsWindow" } }) };

pub const CommandContribution = struct {
    allocator: Allocator,
    model: *Model,
    io: std.Io,
    snapshot_io: std.Io,
    quick_input: *QuickInputService,
    configuration: *const IConfigurationService,
    editors: *const IEditorService,
    opening: *EditorOpening,
    statusbar: *const IStatusbarService,
    dialogs: *const dialogs.IDialogService,
    publish_arena: std.heap.ArenaAllocator,
    publish_root: ?[]const u8 = null,
    picking_fetch: bool = false,
    host: Host,

    pub const Host = struct {
        context: *anyopaque,
        focus_editor: *const fn (*anyopaque) void,
        did_run_operation: *const fn (*anyopaque) void,
        files_changed: *const fn (*anyopaque, []const FileChange) void,
        request_frame: *const fn (*anyopaque) void,
        refresh: *const fn (*anyopaque) void,
    };

    pub const Services = struct {
        io: std.Io,
        snapshot_io: std.Io,
        quick_input: *QuickInputService,
        configuration: *const IConfigurationService,
        editors: *const IEditorService,
        opening: *EditorOpening,
        statusbar: *const IStatusbarService,
        dialogs: *const dialogs.IDialogService,
        host: Host,
    };

    pub fn init(allocator: Allocator, model: *Model, services: Services) CommandContribution {
        return .{
            .allocator = allocator,
            .model = model,
            .io = services.io,
            .snapshot_io = services.snapshot_io,
            .quick_input = services.quick_input,
            .configuration = services.configuration,
            .editors = services.editors,
            .opening = services.opening,
            .statusbar = services.statusbar,
            .dialogs = services.dialogs,
            .publish_arena = std.heap.ArenaAllocator.init(allocator),
            .host = services.host,
        };
    }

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
            .statusbar = self.statusbar.*,
            .host = .{
                .context = self,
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

    pub fn runResourceAction(self: *CommandContribution, action: scm.ResourceAction, resource: *const scm.ISCMResource) void {
        const target = self.commands() catch |err| {
            self.status("Source Control action failed: {s}", .{@errorName(err)});
            return;
        };
        target.runResourceAction(action, resource) catch |err| self.status("Source Control action failed: {s}", .{@errorName(err)});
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

    /// Schedules a repository operation and reports synchronous scheduling
    /// failures through the same completion callback.
    fn scheduleOperation(
        self: *CommandContribution,
        root: []const u8,
        operation: operation_mod.Operation,
        request: repository_mod.OperationRequest,
        handler: repository_mod.OperationHandler,
    ) void {
        const repository = self.model.repositoryForRoot(root) orelse {
            handler.complete(handler.context, error.RepositoryChanged);
            return;
        };
        repository.startOperation(operation, request, handler) catch |err| handler.complete(handler.context, err);
    }

    /// Small completion used by one-shot commands: refresh the model state and
    /// optionally report a success or failure message.
    const StatusHandler = struct {
        contribution: *CommandContribution,
        root: []u8,
        failure: []const u8,
        success: ?[]const u8 = null,

        fn complete(context: *anyopaque, result: anyerror!void) void {
            const self: *StatusHandler = @ptrCast(@alignCast(context));
            defer dispose(context);
            if (result) |_| {
                self.contribution.host.did_run_operation(self.contribution.host.context);
                if (self.success) |message| self.contribution.status("{s}", .{message});
            } else |err| {
                if (err == error.Conflict) self.contribution.host.did_run_operation(self.contribution.host.context);
                if (err == error.NoStashFound) return self.contribution.status("There are no stashes in the repository.", .{});
                self.contribution.status("{s}: {s}", .{ self.failure, @errorName(err) });
            }
        }

        fn dispose(context: *anyopaque) void {
            const self: *StatusHandler = @ptrCast(@alignCast(context));
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.destroy(self);
        }
    };

    fn statusHandler(self: *CommandContribution, root: []const u8, failure: []const u8, success: ?[]const u8) ?repository_mod.OperationHandler {
        const state = self.allocator.create(StatusHandler) catch return null;
        const root_copy = self.allocator.dupe(u8, root) catch {
            self.allocator.destroy(state);
            return null;
        };
        state.* = .{ .contribution = self, .root = root_copy, .failure = failure, .success = success };
        return .{ .context = state, .complete = StatusHandler.complete, .dispose = StatusHandler.dispose };
    }

    fn reportStatusHandlerFailure(self: *CommandContribution, failure: []const u8) void {
        self.status("{s}: out of memory", .{failure});
    }

    /// A sync runs as two operations: fetch plus the maybe-rebased probe, then
    /// the pull/push transfer after any warning prompt.
    const SyncFlow = struct {
        contribution: *CommandContribution,
        root: []u8,
        rebase: bool,

        fn create(contribution: *CommandContribution, root: []const u8, rebase: bool) ?*SyncFlow {
            const state = contribution.allocator.create(SyncFlow) catch return null;
            const root_copy = contribution.allocator.dupe(u8, root) catch {
                contribution.allocator.destroy(state);
                return null;
            };
            state.* = .{ .contribution = contribution, .root = root_copy, .rebase = rebase };
            return state;
        }

        fn destroy(self: *SyncFlow) void {
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.destroy(self);
        }
    };

    fn syncRepository(self: *CommandContribution, repository: *repository_mod.Repository, rebase: bool) void {
        const flow = SyncFlow.create(self, repository.root, rebase) orelse {
            self.reportStatusHandlerFailure("Sync failed");
            return;
        };
        self.startSyncCheck(flow);
    }

    fn startSyncCheck(self: *CommandContribution, flow: *SyncFlow) void {
        self.scheduleOperation(flow.root, operation_mod.sync, .{ .sync_check = .{
            .fetch_on_pull = self.configBool("git.fetchOnPull", false),
            .ignore_rebase_warning = self.configBool("git.ignoreRebaseWarning", false),
        } }, .{ .context = flow, .complete = SyncCheck.complete, .dispose = SyncCheck.dispose });
    }

    const SyncCheck = struct {
        fn complete(context: *anyopaque, result: anyerror!void) void {
            const flow: *SyncFlow = @ptrCast(@alignCast(context));
            var handed_off = false;
            defer if (!handed_off) flow.destroy();
            if (result) |_| {
                flow.contribution.startSyncTransfer(flow);
                handed_off = true;
            } else |err| switch (err) {
                error.MaybeRebased => {
                    if (flow.contribution.promptMaybeRebasedFlow(flow)) handed_off = true;
                },
                else => flow.contribution.status("Sync failed: {s}", .{@errorName(err)}),
            }
        }

        fn dispose(context: *anyopaque) void {
            const flow: *SyncFlow = @ptrCast(@alignCast(context));
            flow.destroy();
        }
    };

    fn startSyncTransfer(self: *CommandContribution, flow: *SyncFlow) void {
        self.scheduleOperation(flow.root, operation_mod.sync, .{ .sync_transfer = .{
            .rebase = flow.rebase,
            .tags = self.configBool("git.pullTags", true),
            .auto_stash = self.configBool("git.autoStash", false),
            .follow_tags = self.configBool("git.followTagsWhenSync", false),
        } }, .{ .context = flow, .complete = SyncTransfer.complete, .dispose = SyncTransfer.dispose });
    }

    const SyncTransfer = struct {
        fn complete(context: *anyopaque, result: anyerror!void) void {
            const flow: *SyncFlow = @ptrCast(@alignCast(context));
            defer flow.destroy();
            if (result) |_| {
                flow.contribution.host.did_run_operation(flow.contribution.host.context);
            } else |err| {
                flow.contribution.status("Sync failed: {s}", .{@errorName(err)});
            }
        }

        fn dispose(context: *anyopaque) void {
            const flow: *SyncFlow = @ptrCast(@alignCast(context));
            flow.destroy();
        }
    };

    /// Upstream `checkIfMaybeRebased` warning: Always Pull persists
    /// `git.ignoreRebaseWarning`, Pull continues once and Don't Pull aborts.
    fn promptMaybeRebasedFlow(self: *CommandContribution, flow: *SyncFlow) bool {
        if (self.dialogs.hasDialog()) return false;
        const state = self.allocator.create(MaybeRebasedPrompt) catch return false;
        const head = self.model.repository.?.repository.stateRef().head;
        const message = if (head) |value| blk: {
            if (value.ref.name) |branch_name| {
                break :blk std.fmt.allocPrint(self.allocator, "It looks like the current branch \"{s}\" might have been rebased. Are you sure you still want to pull into it?", .{branch_name}) catch null;
            }
            break :blk null;
        } else null;
        const owned_message = message orelse self.allocator.dupe(u8, "It looks like the current branch might have been rebased. Are you sure you still want to pull into it?") catch {
            self.allocator.destroy(state);
            return false;
        };
        state.* = .{ .contribution = self, .flow = flow, .message = owned_message };
        _ = self.dialogs.prompt(.{
            .message = owned_message,
            .buttons = &.{ "Always Pull", "Pull", "Don't Pull" },
            .severity = .Warning,
        }, .{
            .context = state,
            .complete = MaybeRebasedPrompt.complete,
            .dispose = MaybeRebasedPrompt.dispose,
        }) catch |err| {
            // The caller still owns `flow` when the prompt cannot be shown.
            self.allocator.free(owned_message);
            self.allocator.destroy(state);
            self.status("Sync failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    const MaybeRebasedPrompt = struct {
        contribution: *CommandContribution,
        flow: *SyncFlow,
        message: []u8,
        handed_off: bool = false,

        fn complete(context: *anyopaque, selected: ?usize) void {
            const self: *MaybeRebasedPrompt = @ptrCast(@alignCast(context));
            self.handed_off = true;
            const choice = selected orelse {
                self.flow.destroy();
                return;
            };
            if (choice == 2) {
                self.flow.destroy();
                return;
            }
            if (choice == 0) {
                self.contribution.configuration.updateValue("git.ignoreRebaseWarning", .{ .bool = true }, .USER) catch |err| {
                    self.contribution.status("Could not update git.ignoreRebaseWarning: {s}", .{@errorName(err)});
                };
            }
            self.contribution.startSyncTransfer(self.flow);
        }

        fn dispose(context: *anyopaque) void {
            const self: *MaybeRebasedPrompt = @ptrCast(@alignCast(context));
            if (!self.handed_off) self.flow.destroy();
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

    /// Provider commands retain the repository selected by the SCM view.
    /// Commit dialogs and workers can outlive the original selection.
    pub fn executeProviderCommand(self: *CommandContribution, repository: *repository_mod.Repository, command: scm.Command) !void {
        if (std.mem.eql(u8, command.id, "git.publish") or std.mem.eql(u8, command.id, "git.sync")) {
            if (self.model.repository != repository) return error.NoRepository;
            if (std.mem.eql(u8, command.id, "git.sync")) return self.sync();
            self.publish() catch |err| self.status("Publish failed: {s}", .{@errorName(err)});
            return;
        }
        const action: CommitAction = if (std.mem.eql(u8, command.id, "git.commitAmend"))
            .amend
        else if (std.mem.eql(u8, command.id, "git.commit")) blk: {
            const post = command.arguments orelse break :blk .commit;
            if (post == .string and std.mem.eql(u8, post.string, "git.push")) break :blk .push;
            if (post == .string and std.mem.eql(u8, post.string, "git.sync")) break :blk .sync;
            return error.InvalidArgument;
        } else return error.CommandNotFound;
        try self.commitWithInput(repository, .{ .action = action });
    }

    fn commitWithInput(self: *CommandContribution, repository: *repository_mod.Repository, initial: Commands.CommitRequest) !void {
        const input = repository.input orelse return error.NoRepository;
        if (!input.enabled()) return;
        const message = std.mem.trim(u8, input.value(), " \t\r\n");
        const state = repository.repository.stateRef();
        const total = state.index_changes.len + state.working_tree_changes.len + state.untracked_changes.len;
        const no_staged = state.index_changes.len == 0;
        var request = initial;
        const action = request.action;
        if (self.configBool("git.enableCommitSigning", false)) request.sign_commit = true;
        if (self.configBool("git.alwaysSignOff", false)) request.sign_off = true;
        if (request.empty) {
            if (self.configBool("git.confirmEmptyCommits", true)) {
                self.promptEmptyCommit(repository, message, request);
            } else self.commitNow(repository, message, request);
            return;
        }
        const smart_enabled = self.configBool("git.enableSmartCommit", false);
        if (action != .amend and total == 0 and !state.merge_in_progress and !state.rebase_in_progress) {
            self.promptEmptyCommit(repository, message, request);
            return;
        }
        if (no_staged and total > 0 and !smart_enabled and !request.all and action != .amend) {
            if (!self.configBool("git.suggestSmartCommit", true)) return;
            self.promptSmartCommit(repository, message, request);
            return;
        }
        if (smart_enabled and no_staged) request.all = true;
        self.commitNow(repository, message, request);
    }

    /// Builds the commit plan on the window thread and runs the staging and
    /// commit on a worker.
    fn commitNow(self: *CommandContribution, repository: *repository_mod.Repository, message: []const u8, request: Commands.CommitRequest) void {
        const state = repository.repository.stateRef();
        const action = request.action;
        if (message.len == 0 and action != .amend and !state.rebase_in_progress and (repository.host.helpers == null or !self.configBool("git.useEditorAsCommitInput", true))) {
            self.status("Commit message is required", .{});
            return;
        }
        if (state.merge_changes.len > 0) {
            self.status("Resolve the merge conflicts before committing", .{});
            return;
        }
        const total = state.index_changes.len + state.working_tree_changes.len + state.untracked_changes.len;
        if (total == 0 and action != .amend and !request.empty and !state.merge_in_progress and !state.rebase_in_progress) {
            self.status("No changes to commit", .{});
            return;
        }
        const no_staged = state.index_changes.len == 0;
        if (no_staged and total > 0 and !request.all and action != .amend and !request.empty) {
            self.status("No staged changes to commit", .{});
            return;
        }
        var files: std.ArrayList([]const u8) = .empty;
        defer files.deinit(self.allocator);
        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();
        if (request.all) {
            var tracked_only = false;
            if (self.configuration.getValue("git.smartCommitChanges")) |value| {
                switch (value.*) {
                    .string => |text| tracked_only = std.mem.eql(u8, text, "tracked"),
                    else => {},
                }
            }
            for (state.working_tree_changes) |change| {
                if (std.mem.eql(u8, change.path, "")) continue;
                if (seen.contains(change.path)) continue;
                seen.put(change.path, {}) catch return self.reportStatusHandlerFailure("Commit failed");
                files.append(self.allocator, change.path) catch return self.reportStatusHandlerFailure("Commit failed");
            }
            if (!tracked_only and repository.untrackedMode() == .mixed) for (state.untracked_changes) |change| {
                if (std.mem.eql(u8, change.path, "")) continue;
                if (seen.contains(change.path)) continue;
                seen.put(change.path, {}) catch return self.reportStatusHandlerFailure("Commit failed");
                files.append(self.allocator, change.path) catch return self.reportStatusHandlerFailure("Commit failed");
            };
            if (files.items.len == 0 and no_staged and action != .amend) {
                self.status("No tracked changes to commit", .{});
                return;
            }
        }
        const options = git_mod.GitCommitOptions{
            .use_editor = message.len == 0 and action != .amend and !state.rebase_in_progress,
            .verbose = self.configBool("git.verboseCommit", false),
            .require_user_config = self.configBool("git.requireGitUserConfig", true),
            .amend = action == .amend,
            .sign_commit = request.sign_commit,
            .sign_off = request.sign_off,
            .allow_empty = request.empty,
        };
        const flow = CommitFlow.create(self, repository.root, message, action) orelse {
            self.reportStatusHandlerFailure("Commit failed");
            return;
        };
        self.scheduleOperation(flow.root, operation_mod.commit, .{ .commit = .{
            .message = message,
            .files = files.items,
            .options = options,
        } }, .{ .context = flow, .complete = CommitFlow.complete, .dispose = CommitFlow.dispose });
    }

    const CommitFlow = struct {
        contribution: *CommandContribution,
        root: []u8,
        message: []u8,
        action: CommitAction,

        fn create(contribution: *CommandContribution, root: []const u8, message: []const u8, action: CommitAction) ?*CommitFlow {
            const state = contribution.allocator.create(CommitFlow) catch return null;
            const root_copy = contribution.allocator.dupe(u8, root) catch {
                contribution.allocator.destroy(state);
                return null;
            };
            const message_copy = contribution.allocator.dupe(u8, message) catch {
                contribution.allocator.free(root_copy);
                contribution.allocator.destroy(state);
                return null;
            };
            state.* = .{ .contribution = contribution, .root = root_copy, .message = message_copy, .action = action };
            return state;
        }

        fn destroy(self: *CommitFlow) void {
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.free(self.message);
            self.contribution.allocator.destroy(self);
        }

        fn complete(context: *anyopaque, result: anyerror!void) void {
            const self: *CommitFlow = @ptrCast(@alignCast(context));
            var handed_off = false;
            defer if (!handed_off) self.destroy();
            if (result) |_| {
                self.contribution.host.did_run_operation(self.contribution.host.context);
                if (self.action == .commit or self.action == .amend) {
                    self.contribution.status("Committed", .{});
                    return;
                }
                self.contribution.startPostCommitRemote(self);
                handed_off = true;
            } else |err| {
                self.contribution.status("Commit failed: {s}", .{@errorName(err)});
            }
        }

        fn dispose(context: *anyopaque) void {
            const self: *CommitFlow = @ptrCast(@alignCast(context));
            self.destroy();
        }
    };

    fn startPostCommitRemote(self: *CommandContribution, flow: *CommitFlow) void {
        if (flow.action == .push) {
            self.scheduleOperation(flow.root, operation_mod.push, .{ .remote = .{ .action = .push, .remote_name = null } }, .{ .context = flow, .complete = PostCommit.completePush, .dispose = PostCommit.dispose });
            return;
        }
        self.scheduleOperation(flow.root, operation_mod.pull, .{ .remote = .{ .action = .pull, .remote_name = null } }, .{ .context = flow, .complete = PostCommit.completePull, .dispose = PostCommit.dispose });
    }

    const PostCommit = struct {
        fn completePull(context: *anyopaque, result: anyerror!void) void {
            const flow: *CommitFlow = @ptrCast(@alignCast(context));
            if (result) |_| {
                flow.contribution.scheduleOperation(flow.root, operation_mod.push, .{ .remote = .{ .action = .push, .remote_name = null } }, .{ .context = flow, .complete = completePush, .dispose = dispose });
            } else |err| {
                flow.contribution.status("Committed, but pull failed: {s}", .{@errorName(err)});
                flow.destroy();
            }
        }

        fn completePush(context: *anyopaque, result: anyerror!void) void {
            const flow: *CommitFlow = @ptrCast(@alignCast(context));
            defer flow.destroy();
            if (result) |_| {
                flow.contribution.host.did_run_operation(flow.contribution.host.context);
                flow.contribution.status("Committed", .{});
            } else |err| {
                flow.contribution.status("Committed, but push failed: {s}", .{@errorName(err)});
            }
        }

        fn dispose(context: *anyopaque) void {
            const flow: *CommitFlow = @ptrCast(@alignCast(context));
            flow.destroy();
        }
    };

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
                    if (choice == 1 and self.request.empty) {
                        contribution.configuration.updateValue("git.confirmEmptyCommits", .{ .bool = false }, .USER) catch |err| {
                            contribution.status("Could not update git.confirmEmptyCommits: {s}", .{@errorName(err)});
                        };
                    } else if (choice != 0) return;
                    var next = self.request;
                    next.empty = true;
                    const repository = contribution.model.repositoryForRoot(self.root) orelse return;
                    contribution.commitNow(repository, self.message, next);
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
                    contribution.commitNow(repository, self.message, next);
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
            .message = if (request.empty) "Are you sure you want to create an empty commit?" else "There are no changes to commit.",
            .buttons = if (request.empty) &.{ "Yes", "Yes, Don't Show Again" } else &.{"Create Empty Commit"},
            .severity = if (request.empty) .Warning else .Info,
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

    const RefAction = enum { branch_from, merge, rebase };

    const BranchFromPresentation = struct {
        action: RefAction,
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

        var items: std.ArrayList(QuickPickItem) = .empty;
        if (!detached) {
            // Upstream CheckoutCommandItem labels (ThemeIcons become plain
            // glyphs). `alwaysShow` keeps the commands visible while a branch
            // name is typed so it can become the new branch name.
            try items.append(arena, .{ .item = .{ .id = "command:create-branch", .label = "+ Create new branch...", .always_show = true } });
            try items.append(arena, .{ .item = .{ .id = "command:create-branch-from", .label = "+ Create new branch from...", .always_show = true } });
            try items.append(arena, .{ .item = .{ .id = "command:checkout-detached", .label = "\u{23CF} Checkout detached...", .always_show = true } });
        }
        for (self.checkoutKinds(detached)) |kind| {
            const typed = kind orelse continue;
            try self.appendCheckoutGroup(arena, &items, refs, typed, short_length, detached, repository);
        }
        const picks = try items.toOwnedSlice(arena);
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
        items: *std.ArrayList(QuickPickItem),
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
                try items.append(arena, .{ .separator = .{ .label = switch (kind) {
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
            try items.append(arena, .{ .item = .{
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
            self.startCheckout(repository, .detached, id["ref:detached:".len..]);
        } else if (std.mem.startsWith(u8, id, "ref:local:")) {
            self.startCheckout(repository, .local, id["ref:local:".len..]);
        } else if (std.mem.startsWith(u8, id, "ref:remote:")) {
            self.startCheckout(repository, .remote, id["ref:remote:".len..]);
        } else if (std.mem.startsWith(u8, id, "ref:tag:")) {
            self.startCheckout(repository, .local, id["ref:tag:".len..]);
        }
    }

    /// Which upstream checkout item to run (and rerun after recovery).
    const CheckoutVariant = enum { local, remote, detached };

    /// A scheduled checkout and its dirty-worktree recovery chain.
    const CheckoutFlow = struct {
        contribution: *CommandContribution,
        root: []u8,
        treeish: []u8,
        variant: CheckoutVariant,
        recovered: bool = false,
        pop_after_checkout: bool = false,

        fn create(contribution: *CommandContribution, root: []const u8, variant: CheckoutVariant, treeish: []const u8) ?*CheckoutFlow {
            const state = contribution.allocator.create(CheckoutFlow) catch return null;
            const root_copy = contribution.allocator.dupe(u8, root) catch {
                contribution.allocator.destroy(state);
                return null;
            };
            const treeish_copy = contribution.allocator.dupe(u8, treeish) catch {
                contribution.allocator.free(root_copy);
                contribution.allocator.destroy(state);
                return null;
            };
            state.* = .{ .contribution = contribution, .root = root_copy, .treeish = treeish_copy, .variant = variant };
            return state;
        }

        fn destroy(self: *CheckoutFlow) void {
            self.contribution.allocator.free(self.root);
            self.contribution.allocator.free(self.treeish);
            self.contribution.allocator.destroy(self);
        }

        fn start(self: *CheckoutFlow) void {
            const operation: operation_mod.Operation = switch (self.variant) {
                .local, .detached => operation_mod.checkout(self.treeish),
                .remote => operation_mod.checkoutTracking(self.treeish),
            };
            const request: repository_mod.OperationRequest = switch (self.variant) {
                .local => .{ .checkout = .{
                    .treeish = self.treeish,
                    .options = .{},
                    .pull_before_checkout = self.contribution.configBool("git.pullBeforeCheckout", false),
                } },
                .detached => .{ .checkout_detached = .{ .treeish = self.treeish } },
                .remote => .{ .checkout_remote = .{ .remote_ref = self.treeish } },
            };
            self.contribution.scheduleOperation(self.root, operation, request, .{
                .context = self,
                .complete = complete,
                .dispose = dispose,
            });
        }

        fn complete(context: *anyopaque, result: anyerror!void) void {
            const self: *CheckoutFlow = @ptrCast(@alignCast(context));
            var handed_off = false;
            defer if (!handed_off) self.destroy();
            if (result) |_| {
                self.contribution.host.did_run_operation(self.contribution.host.context);
                if (self.pop_after_checkout) {
                    self.pop_after_checkout = false;
                    if (self.contribution.statusHandler(self.root, "Stash pop failed", null)) |handler| {
                        self.contribution.scheduleOperation(self.root, operation_mod.stash, .{ .stash_pop = null }, handler);
                    }
                }
                return;
            } else |err| switch (err) {
                error.DirtyWorkTree => {
                    if (self.recovered) {
                        self.contribution.status("Checkout failed: {s}", .{@errorName(err)});
                        return;
                    }
                    if (self.contribution.promptDirtyWorktree(self)) handed_off = true;
                },
                else => self.contribution.status("Checkout failed: {s}", .{@errorName(err)}),
            }
        }

        fn dispose(context: *anyopaque) void {
            const self: *CheckoutFlow = @ptrCast(@alignCast(context));
            self.destroy();
        }
    };

    fn startCheckout(self: *CommandContribution, repository: *repository_mod.Repository, variant: CheckoutVariant, treeish: []const u8) void {
        const flow = CheckoutFlow.create(self, repository.root, variant, treeish) orelse {
            self.reportStatusHandlerFailure("Checkout failed");
            return;
        };
        flow.start();
    }

    fn promptDirtyWorktree(self: *CommandContribution, flow: *CheckoutFlow) bool {
        if (self.dialogs.hasDialog()) {
            self.status("Checkout recovery: another dialog is open", .{});
            return false;
        }
        const state = self.allocator.create(DirtyWorktreeRecovery) catch return false;
        state.* = .{ .contribution = self, .flow = flow };
        _ = self.dialogs.prompt(.{
            .message = "Your local changes would be overwritten by checkout.",
            .buttons = &.{ "Stash & Checkout", "Migrate Changes", "Force Checkout" },
            .severity = .Warning,
        }, .{
            .context = state,
            .complete = DirtyWorktreeRecovery.complete,
            .dispose = DirtyWorktreeRecovery.dispose,
        }) catch |err| {
            // The caller still owns `flow` when the prompt cannot be shown.
            self.allocator.destroy(state);
            self.status("Checkout failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    const DirtyWorktreeRecovery = struct {
        contribution: *CommandContribution,
        flow: *CheckoutFlow,
        /// Set once `complete` hands the flow to the recovery step. `dispose`
        /// runs after `complete`, so it must not free a handed-off flow.
        handed_off: bool = false,

        fn complete(context: *anyopaque, selected: ?usize) void {
            const self: *DirtyWorktreeRecovery = @ptrCast(@alignCast(context));
            self.handed_off = true;
            const choice = selected orelse {
                self.flow.destroy();
                return;
            };
            self.flow.recovered = true;
            const step_state = self.contribution.allocator.create(RecoveryStep) catch {
                self.flow.destroy();
                return;
            };
            const pop_after = choice == 1;
            const request: repository_mod.OperationRequest = if (choice == 2)
                .discard_working_changes
            else
                .{ .stash = .{ .include_untracked = true } };
            step_state.* = .{
                .contribution = self.contribution,
                .flow = self.flow,
                .pop_after = pop_after,
                .failure = if (choice == 2) "Checkout failed" else "Stash failed",
            };
            self.contribution.scheduleOperation(self.flow.root, if (choice == 2) operation_mod.clean else operation_mod.stash, request, .{
                .context = step_state,
                .complete = RecoveryStep.complete,
                .dispose = RecoveryStep.dispose,
            });
        }

        fn dispose(context: *anyopaque) void {
            const self: *DirtyWorktreeRecovery = @ptrCast(@alignCast(context));
            if (!self.handed_off) self.flow.destroy();
            self.contribution.allocator.destroy(self);
        }
    };

    const RecoveryStep = struct {
        contribution: *CommandContribution,
        flow: *CheckoutFlow,
        pop_after: bool,
        failure: []const u8,

        fn complete(context: *anyopaque, result: anyerror!void) void {
            const self: *RecoveryStep = @ptrCast(@alignCast(context));
            defer self.contribution.allocator.destroy(self);
            if (result) |_| {
                if (self.pop_after) self.flow.pop_after_checkout = true;
                self.flow.start();
            } else |err| {
                self.contribution.status("{s}: {s}", .{ self.failure, @errorName(err) });
                self.flow.destroy();
            }
        }

        fn dispose(context: *anyopaque) void {
            const self: *RecoveryStep = @ptrCast(@alignCast(context));
            self.flow.destroy();
            self.contribution.allocator.destroy(self);
        }
    };

    fn openBranchFromPicker(self: *CommandContribution, root: []const u8) !void {
        try self.pickRef(root, .branch_from);
    }

    fn pickRef(self: *CommandContribution, root: []const u8, action: RefAction) !void {
        const repository = self.model.repositoryForRoot(root) orelse return error.RepositoryChanged;
        const git = repository.git orelse return error.NoGit;
        if (self.quick_input.isVisible()) self.quick_input.hide();

        const state = try self.allocator.create(BranchFromPresentation);
        state.* = .{
            .action = action,
            .contribution = self,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .root = "",
        };
        errdefer destroyBranchFromPresentation(state);
        const arena = state.arena.allocator();
        state.root = try arena.dupe(u8, root);

        const refs = try git.getRefs(arena, state.root, .{ .sort = self.branchSortOrder() }, git_mod.CancellationToken.None);
        const short_length = self.configInteger("git.commitShortHashLength", 7);
        var items: std.ArrayList(QuickPickItem) = .empty;
        const current = repository.repository.stateRef().head;
        if (action == .branch_from) {
            const head_commit = if (current) |head| head.ref.commit else null;
            try items.append(arena, .{ .item = .{
                .id = "ref:head",
                .label = "HEAD",
                .description = try arena.dupe(u8, shortCommit(head_commit, short_length)),
                .always_show = true,
            } });
            for (self.checkoutKinds(false)) |kind| {
                const typed = kind orelse continue;
                try self.appendCheckoutGroup(arena, &items, refs, typed, short_length, false, null);
            }
        } else {
            const upstream = if (current) |head| head.upstream else null;
            const remote = if (upstream) |u| try std.fmt.allocPrint(arena, "{s}/{s}", .{ u.remote, u.name }) else null;
            var choices: std.ArrayList(git_mod.GitRef) = .empty;
            for (refs) |ref| {
                const name = ref.name orelse continue;
                if (ref.ref_type == .head and current != null and std.mem.eql(u8, name, current.?.ref.name orelse "")) continue;
                if (ref.ref_type == .remote_head and remote != null and std.mem.eql(u8, name, remote.?)) {
                    if (action == .rebase) try items.append(arena, .{ .item = .{
                        .id = try std.fmt.allocPrint(arena, "ref:remote:{s}", .{name}),
                        .label = name,
                        .description = try arena.dupe(u8, shortCommit(ref.commit, short_length)),
                    } });
                    continue;
                }
                try choices.append(arena, ref);
            }
            for ([_]CheckoutKind{ .local, .remote, .tag }) |kind| {
                if (action == .rebase and kind == .tag) continue;
                try self.appendCheckoutGroup(arena, &items, choices.items, kind, short_length, false, null);
            }
        }
        const picks = try items.toOwnedSlice(arena);
        try self.quick_input.showPick(picks, .{
            .placeholder = switch (action) {
                .branch_from => "Select a ref to create the branch from",
                .merge => "Select a branch or tag to merge from",
                .rebase => "Select a branch to rebase onto",
            },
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
        switch (state.action) {
            .branch_from => self.promptCreateBranchName(state.root, target, ""),
            .merge => try self.runBranchOperation(state.root, operation_mod.merge, .{ .merge = target orelse return }, "Merge failed"),
            .rebase => try self.runBranchOperation(state.root, operation_mod.rebase, .{ .rebase = .{ .branch = target orelse return } }, "Rebase failed"),
        }
    }

    fn runBranchOperation(self: *CommandContribution, root: []const u8, operation: operation_mod.Operation, request: repository_mod.OperationRequest, failure: []const u8) !void {
        const handler = self.statusHandler(root, failure, null) orelse return error.OutOfMemory;
        self.scheduleOperation(root, operation, request, handler);
    }

    fn mergeOrRebase(self: *CommandContribution, comptime action: RefAction) !void {
        const repository = self.model.repository orelse return;
        try self.pickRef(repository.root, action);
    }

    fn abortMerge(self: *CommandContribution) !void {
        const repo = self.model.repository orelse return;
        try self.runBranchOperation(repo.root, operation_mod.merge_abort, .merge_abort, "Abort merge failed");
    }

    fn abortRebase(self: *CommandContribution) !void {
        const repo = self.model.repository orelse return;
        try self.runBranchOperation(repo.root, operation_mod.rebase_abort, .rebase_abort, "Abort rebase failed");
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
        var combined: std.ArrayList(u8) = .empty;
        defer combined.deinit(self.allocator);
        try combined.appendSlice(self.allocator, state.prefix);
        try combined.appendSlice(self.allocator, typed);
        const trimmed = std.mem.trim(u8, combined.items, " \t\r\n");
        if (trimmed.len == 0) {
            self.status("Branch name is required", .{});
            return;
        }
        self.createBranchFromName(state.root, state.target, trimmed) catch |err| self.status("Create branch failed: {s}", .{@errorName(err)});
    }

    fn createBranchFromName(self: *CommandContribution, root: []const u8, target: ?[]const u8, raw: []const u8) !void {
        _ = self.model.repositoryForRoot(root) orelse return error.RepositoryChanged;
        const whitespace_char = self.configString("git.branchWhitespaceChar") orelse "-";
        const name = try sanitizeBranchName(self.allocator, raw, whitespace_char);
        defer self.allocator.free(name);
        if (name.len == 0) return error.EmptyBranchName;
        const handler = self.statusHandler(root, "Create branch failed", null) orelse {
            self.reportStatusHandlerFailure("Create branch failed");
            return;
        };
        self.scheduleOperation(root, operation_mod.branch, .{ .create_branch = .{ .name = name, .ref = target } }, handler);
    }

    pub fn deinit(self: *CommandContribution) void {
        if (self.quick_input.handler_context == @as(*anyopaque, self)) self.quick_input.hide();
        self.publish_arena.deinit();
    }

    fn status(self: *CommandContribution, comptime fmt: []const u8, args: anytype) void {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, fmt, args) catch return;
        self.statusbar.showHint(message);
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
        var working = if (left == .working or right == .working) try self.opening.snapshotWorkingText(path) else null;
        defer if (working) |*text| text.deinit();
        const source = try self.model.snapshotSource(self.snapshot_io, path, if (working) |text| text.items else null, left, right, self.opening.hasSnapshotDiff(path, left_label, right_label));
        try self.opening.requestOpenSnapshotDiff(self.configuration.*, path, source, left_label, right_label);
    }

    /// Open the Graph history source by its upstream source URI. The registered
    /// resolver owns the ordered resource set and its readiness lifecycle.
    pub fn openRefDiff(self: *CommandContribution, path: []const u8, original_path: ?[]const u8, left: ?[]const u8, right: []const u8, left_label: []const u8, right_label: []const u8) !void {
        const source = try self.model.revisionSnapshotSource(self.snapshot_io, path, original_path, left, right);
        try self.opening.requestOpenSnapshotDiff(self.configuration.*, path, source, left_label, right_label);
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
        // Resolve ref "~" again and refresh the same open diff input. A
        // live modified document is retained by the editor service.
        try self.openDiff(path, .index, .working);
    }

    fn diffStageHunkAtCursor(_: *anyopaque, accessor: ServicesAccessor) !void {
        const service = @import("../../../vs/editor/browser/services/codeEditorService.zig");
        const diff = (try accessor.get(service.code_editor_service_id)).getFocusedDiffEditor() orelse return;
        try diff.runGutterHunk("git.diff.stageHunk");
    }

    fn unstageSelectedRanges(context: *anyopaque, accessor: ServicesAccessor) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        const service = @import("../../../vs/editor/browser/services/codeEditorService.zig");
        const editors = try accessor.get(service.code_editor_service_id);
        const diff = editors.getFocusedDiffEditor() orelse return;
        const modified = diff.getModifiedEditor() orelse return;
        const active = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor();
        if (!@TypeOf(modified).same(active, modified)) return;
        const document = modified.getDocument() orelse return;
        const index = modified.getModel() orelse return;
        const original = (diff.getOriginalEditor() orelse return).getModel() orelse return;
        var temp = std.heap.ArenaAllocator.init(self.allocator);
        defer temp.deinit();
        const a = temp.allocator();
        if (!std.mem.eql(u8, original.uri().scheme, "git") or !std.mem.eql(u8, index.uri().scheme, "git")) return;
        const git_uri = @import("uri.zig");
        const head = try git_uri.fromGitUri(a, original.uri());
        const params = try git_uri.fromGitUri(a, index.uri());
        if (!std.mem.eql(u8, head.ref, "HEAD") or params.ref.len != 0) return;
        const provider = self.model.getRepository(params.path) orelse return;
        const index_group = for (provider.interface().groups()) |group| {
            if (std.mem.eql(u8, group.id, "index")) break group;
        } else return;
        for (index_group.resources()) |resource| {
            if (try @import("util.zig").pathEquals(a, resource.source_path, params.path)) break;
        } else return;

        const result = diff.getDiffComputationResult() orelse return;
        if (!result.up_to_date) return;
        const selections = try modified.getSelections();
        defer modified.allocator.free(selections);
        const ranges = try staging.toLineRanges(a, selections, index);
        var inverted: std.ArrayList(staging.LineChange) = .empty;
        for (result.changes2) |mapping| {
            const change = @import("../../../vs/editor/common/diff/legacyLinesDiffComputer.zig").toLineChange(mapping.line_range_mapping);
            for (ranges) |range| {
                if (staging.intersectDiffWithRange(index, change, range)) |selected| {
                    try inverted.append(a, staging.invertLineChange(selected));
                    break;
                }
            }
        }
        if (inverted.items.len == 0) {
            self.status("The selection range does not contain any changes.", .{});
            return;
        }
        const text = try staging.applyLineChanges(a, index, original, inverted.items);
        const Encoding = @import("../../../vs/workbench/services/textfile/common/encoding.zig").Encoding;
        try provider.stage(params.path, text, std.meta.stringToEnum(Encoding, document.encodingName()) orelse return error.InvalidEncoding);
        try self.openRefDiff(params.path, head.path, head.ref, params.ref, "HEAD", "Index");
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
                        support_sort.stable(staging.LineChange, inverted.items, {}, staging.compareLineChanges);
                        const text = try staging.applyLineChanges(a, editor.model, changes.original_model, inverted.items);
                        try provider.stage(path, text, std.meta.stringToEnum(@import("../../../vs/workbench/services/textfile/common/encoding.zig").Encoding, editor.getEncoding()) orelse .utf8);
                    },
                }
                if (operation != .unstage) try editor.setCursorPosition(.init(@min(selected.modifiedStartLineNumber +| 1, editor.model.getLineCount()), 1));
                if (operation == .revert) provider.updateModelState();
            }
        }.run;
    }

    // Native Git uses "working" for the upstream "workingTree" group.
    fn matchesResourceGroup(actual: []const u8, requested: []const u8) bool {
        return std.mem.eql(u8, actual, requested) or
            (std.mem.eql(u8, requested, "working") and std.mem.eql(u8, actual, "workingTree"));
    }

    fn viewResourceGroupChanges(self: *CommandContribution, group_id: []const u8, resource_group: ?*const scm.ISCMResourceGroup) !void {
        const repository = if (resource_group) |group| blk: {
            if (!std.mem.eql(u8, group.provider.provider_id, "git") or !matchesResourceGroup(group.id, group_id)) return error.InvalidScmResource;
            break :blk self.model.repositoryForRoot(group.provider.root_path orelse return error.NoRepository) orelse return error.NoRepository;
        } else self.model.repository orelse return error.NoRepository;
        const group = for (repository.interface().groups()) |candidate| {
            if (matchesResourceGroup(candidate.id, group_id)) break candidate;
        } else return;
        if (group.resources().len == 0) {
            self.statusbar.showHint(if (std.mem.eql(u8, group_id, "index")) "The repository does not have any staged changes." else "The repository does not have any changes.");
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
    const working_tree = Expr{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = "workingTree" } } };
    const working_group = Expr{ .Or = @constCast(&[_]*const Expr{ &working_tree, &native_working }) };
    const native_working = Expr{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = "working" } } };
    const staged_group = Expr{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = "index" } } };
    const git_provider = Expr{ .Equals = .{ .key = "scmProvider", .value = .{ .string = "git" } } };
    const working_group_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_provider, &working_group }) };
    const staged_group_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_provider, &staged_group }) };

    // The multi-diff toolbar forwards a URI, unlike the SCM tree's resource
    // argument. Match either side, including the original of a deleted file.
    fn FileAction(comptime action: scm.ResourceAction) type {
        return struct {
            const group_id = if (action == .stage) "working" else "index";

            fn run(context: *anyopaque, accessor: ServicesAccessor) !void {
                const service = @import("../../../vs/editor/browser/services/codeEditorService.zig");
                const editors = try accessor.get(service.code_editor_service_id);
                const active = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor() orelse return;
                try runForUri(@ptrCast(@alignCast(context)), (active.getModel() orelse return).uri());
            }

            fn runWithArgument(context: *anyopaque, _: ServicesAccessor, argument: CommandArgument) !void {
                const uri = argument.as(std.Uri) orelse return error.InvalidArgument;
                try runForUri(@ptrCast(@alignCast(context)), uri.*);
            }

            fn runForUri(self: *CommandContribution, uri: std.Uri) !void {
                const std_uri = @import("../../../vs/base/common/stdUri.zig");
                const key = try std_uri.resourceKey(self.allocator, uri);
                defer self.allocator.free(key);
                for (self.model.repositories()) |repository| {
                    for (repository.interface().groups()) |group| {
                        if (!matchesResourceGroup(group.id, group_id)) continue;
                        for (group.resources()) |*resource| {
                            for ([_]?[]const u8{ resource.multi_diff_modified_uri, resource.multi_diff_original_uri }) |candidate| {
                                const parsed = try std.Uri.parse(candidate orelse continue);
                                const other = try std_uri.resourceKey(self.allocator, parsed);
                                defer self.allocator.free(other);
                                if (std.mem.eql(u8, key, other)) return self.commandsFor(repository).runResourceAction(action, resource);
                            }
                        }
                    }
                }
            }
        };
    }

    pub fn multiDiffActions(self: *CommandContribution) [4]platform_actions.Action2 {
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
            .{
                .command = .{ .id = "git.stageFile", .title = "Stage Changes", .category = "Git", .icon = "add", .precondition = &not_operation },
                .menus = &.{.{ .id = platform_actions.menu_ids.MultiDiffEditorFileToolbar, .group = "navigation", .when = &working_group_visible }},
                .context = self,
                .run_fn = FileAction(.stage).run,
                .run_with_argument_fn = FileAction(.stage).runWithArgument,
            },
            .{
                .command = .{ .id = "git.unstageFile", .title = "Unstage Changes", .category = "Git", .icon = "remove", .precondition = &not_operation },
                .menus = &.{.{ .id = platform_actions.menu_ids.MultiDiffEditorFileToolbar, .group = "navigation", .when = &staged_group_visible }},
                .context = self,
                .run_fn = FileAction(.unstage).run,
                .run_with_argument_fn = FileAction(.unstage).runWithArgument,
            },
        };
    }

    pub fn diffActions(self: *CommandContribution) [6]platform_actions.Action2 {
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
                .command = .{ .id = "git.unstageSelectedRanges", .title = "Unstage Selected Ranges", .category = "Git", .precondition = &not_operation },
                .menus = &.{
                    .{ .id = platform_actions.menu_ids.CommandPalette, .when = &unstage_ranges_palette },
                    .{ .id = platform_actions.menu_ids.EditorContext, .group = "2_git", .order = 2, .when = &unstage_ranges_editor },
                    .{ .id = platform_actions.menu_ids.EditorTitle, .group = "2_git", .order = 4, .when = &unstage_ranges_title },
                },
                .context = self,
                .run_fn = unstageSelectedRanges,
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
        self.startRemote(repository.root, action, remote);
    }

    fn startRemote(self: *CommandContribution, root: []const u8, action: git_mod.Git.RemoteAction, remote: ?[]const u8) void {
        const failure: []const u8 = switch (action) {
            .fetch, .fetch_default, .fetch_prune => "Fetch failed",
            .pull, .pull_rebase => "Pull failed",
            .push, .push_follow_tags => "Push failed",
            .publish => "Publish failed",
        };
        const operation: operation_mod.Operation = switch (action) {
            .fetch, .fetch_default, .fetch_prune => operation_mod.fetch,
            .pull, .pull_rebase => operation_mod.pull,
            .push, .push_follow_tags => operation_mod.push,
            .publish => operation_mod.publish,
        };
        const handler = self.statusHandler(root, failure, null) orelse {
            self.reportStatusHandlerFailure(failure);
            return;
        };
        self.scheduleOperation(root, operation, .{ .remote = .{ .action = action, .remote_name = remote } }, handler);
    }

    pub fn runRemoteCommand(self: *CommandContribution, comptime action: git_mod.Git.RemoteAction) void {
        self.runRemoteAction(action, null) catch |err| switch (action) {
            .fetch, .fetch_default, .fetch_prune => self.status("Fetch failed: {s}", .{@errorName(err)}),
            .pull, .pull_rebase => self.status("Pull failed: {s}", .{@errorName(err)}),
            .push, .push_follow_tags => self.status("Push failed: {s}", .{@errorName(err)}),
            .publish => self.status("Publish failed: {s}", .{@errorName(err)}),
        };
    }

    pub fn publish(self: *CommandContribution) !void {
        try self.pickRemote(false);
    }

    fn pickRemote(self: *CommandContribution, fetch: bool) !void {
        const provider = self.model.repository orelse return;
        if (self.quick_input.isVisible()) self.quick_input.hide();
        _ = self.publish_arena.reset(.retain_capacity);
        const arena = self.publish_arena.allocator();
        const remotes = provider.repository.stateRef().remotes;
        var items: std.ArrayList(QuickPickItem) = .empty;
        self.picking_fetch = fetch;
        const head = provider.repository.stateRef().head;
        const upstream = if (head) |current| current.upstream else null;
        for (remotes) |remote| {
            if (!fetch and remote.is_read_only) continue;
            const name = try arena.dupe(u8, remote.name);
            const item = QuickPickItem{ .item = .{ .id = name, .label = name } };
            if (fetch and upstream != null and std.mem.eql(u8, upstream.?.remote, name))
                try items.insert(arena, 0, item)
            else
                try items.append(arena, item);
        }
        if (fetch) {
            try items.append(arena, .{ .separator = .{} });
            try items.append(arena, .{ .item = .{ .id = "", .label = "Fetch From All Remotes" } });
        }
        if (items.items.len == 0) {
            self.status("No remote to publish to", .{});
            return;
        }
        self.publish_root = try arena.dupe(u8, provider.root);
        errdefer self.publish_root = null;
        try self.quick_input.showPick(items.items, .{
            .placeholder = if (fetch) "Select a remote to fetch" else "Select a Remote to Publish the Branch",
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
        if (self.picking_fetch) {
            if (item.id.len == 0) self.startRemote(repository.root, .fetch, null) else self.startRemote(repository.root, .fetch_default, item.id);
        } else self.startRemote(repository.root, .publish, item.id);
    }

    fn refresh(self: *CommandContribution) !void {
        self.host.refresh(self.host.context);
    }

    fn commit(self: *CommandContribution) !void {
        try self.commitVariant(.{});
    }

    fn commitVariant(self: *CommandContribution, comptime request: Commands.CommitRequest) !void {
        const provider = self.model.repository orelse return;
        try self.commitWithInput(provider, request);
    }

    fn gitAction(self: *CommandContribution, id: []const u8, title: []const u8, comptime run: anytype, comptime args: anytype) platform_actions.Action2 {
        var action = self.actionDescriptor(id, title, run, args);
        action.command.category = "Git";
        return action;
    }

    fn remoteCommand(self: *CommandContribution, comptime action: git_mod.Git.RemoteAction) !void {
        const provider = self.model.repository orelse return;
        const count = provider.repository.stateRef().remotes.len;
        switch (action) {
            .fetch, .fetch_default, .fetch_prune => {
                if (count == 0) return self.status("This repository has no remotes configured to fetch from.", .{});
                if (action == .fetch_default and count > 1) return self.pickRemote(true);
            },
            .pull, .pull_rebase => if (count == 0) return self.status("Your repository has no remotes configured to pull from.", .{}),
            else => {},
        }
        self.runRemoteCommand(action);
    }

    fn activeUri(accessor: ServicesAccessor) !?std.Uri {
        const service = @import("../../../vs/editor/browser/services/codeEditorService.zig");
        const editors = try accessor.get(service.code_editor_service_id);
        const active = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor() orelse return null;
        return (active.getModel() orelse return null).uri();
    }

    fn filePath(arena: Allocator, uri: std.Uri) !?[]const u8 {
        if (std.mem.eql(u8, uri.scheme, "git")) return (try @import("uri.zig").fromGitUri(arena, uri)).path;
        if (!std.mem.eql(u8, uri.scheme, "file")) return null;
        return try @import("../../../vs/base/common/stdUri.zig").fsPath(uri, arena);
    }

    /// CommandCenter.getSCMResource resolves the editor's URI. The same
    /// file can have both staged and working changes.
    fn getSCMResource(self: *CommandContribution, uri: std.Uri) !?*const scm.ISCMResource {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const path = try filePath(scratch.allocator(), uri) orelse return null;
        const repository = self.model.getRepository(path) orelse return null;
        for ([_][]const u8{ "working", "index", "merge" }) |id| {
            for (repository.interface().groups()) |group| {
                if (!matchesResourceGroup(group.id, id)) continue;
                for (group.resources()) |*resource| {
                    if (std.mem.eql(u8, resource.source_path, path)) return resource;
                }
            }
        }
        return null;
    }

    fn openChange(context: *anyopaque, accessor: ServicesAccessor) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        const uri = try activeUri(accessor) orelse return;
        self.runResourceAction(.open_change, try self.getSCMResource(uri) orelse return);
    }

    fn openFile(context: *anyopaque, accessor: ServicesAccessor) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        try self.openFileUri(accessor, null);
    }

    fn openFileUri(self: *CommandContribution, accessor: ServicesAccessor, argument: ?std.Uri) !void {
        const service = @import("../../../vs/editor/browser/services/codeEditorService.zig");
        const editors = try accessor.get(service.code_editor_service_id);
        const active = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor();
        const previous = if (active) |control| control.getModel() else null;
        const uri = argument orelse (previous orelse return).uri();
        if (argument == null) {
            if (try self.getSCMResource(uri)) |resource| {
                if (resource.decorations.strike_through) return;
            }
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const std_uri = @import("../../../vs/base/common/stdUri.zig");
        // Terminal comparisons without a provider have a virtual file URI.
        const path = if (argument == null and std.mem.eql(u8, uri.scheme, "vscode-diff"))
            try std_uri.fsPath(uri, arena)
        else
            try filePath(arena, uri) orelse return;

        // Capture the selection before opening replaces the active editor.
        var options = @import("../../../vs/workbench/services/editor/common/editorService.zig").OpenOptions{};
        if (previous) |model| {
            const previous_path = try std_uri.path(model.uri(), arena);
            if (std.mem.eql(u8, previous_path, path)) {
                const selection = active.?.getSelection();
                options.selection_model = .init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
            }
        }
        try self.editors.openEditor(path, options);
    }

    fn actionDescriptor(self: *CommandContribution, id: []const u8, title: []const u8, comptime run: anytype, comptime args: anytype) platform_actions.Action2 {
        return .{
            .command = .{ .id = id, .title = title, .category = "Source Control", .precondition = &git_command_visible },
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
        return self.gitAction(id, title, run, .{});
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

    /// Terminal affordance for the progress-notification Cancel button.
    pub fn cancelOperationAction(self: *CommandContribution) platform_actions.Action2 {
        var action = self.actionDescriptor("git.cancelOperation", "Cancel Git Operation", cancelOperation, .{});
        action.command.category = "Git";
        action.command.precondition = &operation_running;
        return action;
    }

    fn cancelOperation(self: *CommandContribution) !void {
        const repository = self.model.repository orelse return;
        _ = repository.cancelOperation();
    }

    pub fn checkoutActions(self: *CommandContribution) [8]platform_actions.Action2 {
        var merge_abort = self.visibleActionDescriptor("git.mergeAbort", "Abort Merge", abortMerge);
        merge_abort.command.precondition = &merge_active;
        var rebase_abort = self.visibleActionDescriptor("git.rebaseAbort", "Abort Rebase", abortRebase);
        rebase_abort.command.precondition = &rebase_active;
        return .{
            self.visibleActionDescriptor("git.checkout", "Checkout to...", checkoutAction),
            self.visibleActionDescriptor("git.checkoutDetached", "Checkout to (Detached)...", checkoutDetachedAction),
            self.visibleActionDescriptor("git.branch", "Create Branch...", branchAction),
            self.visibleActionDescriptor("git.branchFrom", "Create Branch From...", branchFromAction),
            self.gitAction("git.merge", "Merge...", mergeOrRebase, .{RefAction.merge}),
            merge_abort,
            self.gitAction("git.rebase", "Rebase Branch...", mergeOrRebase, .{RefAction.rebase}),
            rebase_abort,
        };
    }

    fn stageAll(self: *CommandContribution) !void {
        const repository = self.model.repository orelse return;
        const state = repository.repository.stateRef();
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(self.allocator);
        for (state.working_tree_changes) |change| try paths.append(self.allocator, change.path);
        if (repository.untrackedMode() == .mixed) {
            for (state.untracked_changes) |change| try paths.append(self.allocator, change.path);
        }
        if (paths.items.len == 0) return;
        try repository.runResourceAction(.stage, paths.items);
    }

    fn unstageAll(self: *CommandContribution) !void {
        const repository = self.model.repository orelse return;
        const state = repository.repository.stateRef();
        if (state.index_changes.len == 0) return;
        const has_head = if (state.head) |branch_ref| branch_ref.ref.commit != null else false;
        try repository.runResourceAction(if (has_head) .unstage else .unstage_unborn, &.{"."});
    }

    const StashMode = enum { tracked, include_untracked, staged };
    const StashPrompt = struct {
        owner: *CommandContribution,
        root: []const u8,
        mode: StashMode,

        fn dispose(self: *StashPrompt) void {
            const a = self.owner.allocator;
            a.free(self.root);
            a.destroy(self);
        }

        fn complete(context: *anyopaque, value: ?[]const u8) !void {
            const prompt: *StashPrompt = @ptrCast(@alignCast(context));
            defer prompt.dispose();
            const message = value orelse return;
            const self = prompt.owner;
            const handler = self.statusHandler(prompt.root, "Stash failed", null) orelse return error.OutOfMemory;
            self.scheduleOperation(prompt.root, operation_mod.stash, .{ .stash = .{
                .include_untracked = prompt.mode == .include_untracked,
                .staged = prompt.mode == .staged,
                .message = if (message.len == 0) null else message,
            } }, handler);
        }
    };

    fn stash(self: *CommandContribution, mode: StashMode) !void {
        const provider = self.model.repository orelse return;
        const state = provider.repository.stateRef();
        if (state.index_changes.len == 0) {
            if (mode == .staged) return self.status("There are no staged changes to stash.", .{});
            if (state.working_tree_changes.len == 0 and (mode != .include_untracked or state.untracked_changes.len == 0))
                return self.status("There are no changes to stash.", .{});
        }
        const prompt = try self.allocator.create(StashPrompt);
        errdefer self.allocator.destroy(prompt);
        prompt.* = .{ .owner = self, .root = try self.allocator.dupe(u8, provider.root), .mode = mode };
        errdefer self.allocator.free(prompt.root);
        try self.quick_input.input("Stash message", StashPrompt.complete, prompt);
    }

    fn restoreLatest(self: *CommandContribution, pop: bool) !void {
        const provider = self.model.repository orelse return;
        const handler = self.statusHandler(provider.root, if (pop) "Pop stash failed" else "Apply stash failed", null) orelse return error.OutOfMemory;
        self.scheduleOperation(provider.root, operation_mod.stash, if (pop) .{ .stash_pop = null } else .{ .stash_apply = null }, handler);
    }

    pub fn stashActions(self: *CommandContribution) [5]platform_actions.Action2 {
        var actions = [_]platform_actions.Action2{
            self.actionDescriptor("git.stash", "Stash", stash, .{StashMode.tracked}),
            self.actionDescriptor("git.stashStaged", "Stash Staged", stash, .{StashMode.staged}),
            self.actionDescriptor("git.stashIncludeUntracked", "Stash (Include Untracked)", stash, .{StashMode.include_untracked}),
            self.actionDescriptor("git.stashPopLatest", "Pop Latest Stash", restoreLatest, .{true}),
            self.actionDescriptor("git.stashApplyLatest", "Apply Latest Stash", restoreLatest, .{false}),
        };
        for (&actions) |*action| action.command.category = "Git";
        return actions;
    }

    // The native picker currently offers existing workspace folders.
    fn initRepository(self: *CommandContribution) !void {
        const binding = self.model.workspace_binding orelse return;
        const folders = binding.workspace.getWorkspace().folders.items;
        if (folders.len == 0) return self.status("Open a folder to initialize a repository", .{});
        if (self.quick_input.isVisible()) self.quick_input.hide();
        _ = self.publish_arena.reset(.retain_capacity);
        const a = self.publish_arena.allocator();
        const items = try a.alloc(QuickPickItem, folders.len);
        for (folders, items) |folder, *item| {
            const root = try a.dupe(u8, folder.resource);
            item.* = .{ .item = .{ .id = root, .label = try a.dupe(u8, folder.name), .description = root } };
        }
        try self.quick_input.showPick(items, .{ .placeholder = "Pick workspace folder to initialize git repo in" }, onInitPick, self);
    }

    fn onInitPick(context: *anyopaque, picker: *QuickPick) !void {
        const self: *CommandContribution = @ptrCast(@alignCast(context));
        const binding = self.model.workspace_binding orelse return;
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        for (binding.workspace.getWorkspace().folders.items) |folder| {
            if (!std.mem.eql(u8, item.id, folder.resource)) continue;
            const initial_branch = try sanitizeBranchName(self.allocator, self.configString("git.defaultBranchName") orelse "main", self.configString("git.branchWhitespaceChar") orelse "-");
            defer self.allocator.free(initial_branch);
            if (binding.host.init_repository) |initialize| try initialize(binding.host.context, folder.resource, initial_branch);
            break;
        }
    }

    pub fn refreshActions(self: *CommandContribution) [14]platform_actions.Action2 {
        var initialize = self.visibleActionDescriptor("git.init", "Initialize Repository", initRepository);
        initialize.command.precondition = &can_init;
        return .{
            initialize,
            self.visibleActionDescriptor("git.stageAll", "Stage All Changes", stageAll),
            self.visibleActionDescriptor("git.unstageAll", "Unstage All Changes", unstageAll),
            self.actionDescriptor("git.refresh", "Refresh", refresh, .{}),
            self.actionDescriptor("git.commit", "Commit", commit, .{}),
            self.gitAction("git.commitAmend", "Commit (Amend)", commitVariant, .{Commands.CommitRequest{ .action = .amend }}),
            self.gitAction("git.commitSigned", "Commit (Signed Off)", commitVariant, .{Commands.CommitRequest{ .sign_off = true }}),
            self.gitAction("git.commitStaged", "Commit Staged", commitVariant, .{Commands.CommitRequest{}}),
            self.gitAction("git.commitStagedSigned", "Commit Staged (Signed Off)", commitVariant, .{Commands.CommitRequest{ .sign_off = true }}),
            self.gitAction("git.commitStagedAmend", "Commit Staged (Amend)", commitVariant, .{Commands.CommitRequest{ .action = .amend }}),
            self.gitAction("git.commitAll", "Commit All", commitVariant, .{Commands.CommitRequest{ .all = true }}),
            self.gitAction("git.commitAllSigned", "Commit All (Signed Off)", commitVariant, .{Commands.CommitRequest{ .all = true, .sign_off = true }}),
            self.gitAction("git.commitAllAmend", "Commit All (Amend)", commitVariant, .{Commands.CommitRequest{ .all = true, .action = .amend }}),
            self.gitAction("git.commitEmpty", "Commit Empty", commitVariant, .{Commands.CommitRequest{ .empty = true }}),
        };
    }

    pub fn remoteActions(self: *CommandContribution) [11]platform_actions.Action2 {
        return .{
            self.actionDescriptor("git.fetchAll", "Fetch From All Remotes", remoteCommand, .{git_mod.Git.RemoteAction.fetch}),
            self.actionDescriptor("git.pullRef", "Pull", remoteCommand, .{git_mod.Git.RemoteAction.pull}),
            self.actionDescriptor("git.pushRef", "Push", remoteCommand, .{git_mod.Git.RemoteAction.push}),
            self.actionDescriptor("git.publish", "Publish Branch", publish, .{}),
            self.visibleActionDescriptor("git.sync", "Sync", syncAction),
            self.gitAction("git.fetch", "Fetch", remoteCommand, .{git_mod.Git.RemoteAction.fetch_default}),
            self.gitAction("git.fetchPrune", "Fetch (Prune)", remoteCommand, .{git_mod.Git.RemoteAction.fetch_prune}),
            self.gitAction("git.pull", "Pull", remoteCommand, .{git_mod.Git.RemoteAction.pull}),
            self.gitAction("git.pullRebase", "Pull (Rebase)", remoteCommand, .{git_mod.Git.RemoteAction.pull_rebase}),
            self.gitAction("git.push", "Push", remoteCommand, .{git_mod.Git.RemoteAction.push}),
            self.gitAction("git.pushWithTags", "Push (Follow Tags)", remoteCommand, .{git_mod.Git.RemoteAction.push_follow_tags}),
        };
    }

    // extensions/git/package.json, scm/resourceState/context. The native
    // provider can fold untracked resources into its working group.
    const merge_group = Expr{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = "merge" } } };
    const untracked_group = Expr{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = "untracked" } } };
    const stage_groups = Expr{ .Or = @constCast(&[_]*const Expr{ &merge_group, &working_group, &untracked_group }) };
    const stage_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_provider, &stage_groups }) };
    const discard_groups = Expr{ .Or = @constCast(&[_]*const Expr{ &working_group, &untracked_group }) };
    const tracked = Expr{ .And = @constCast(&[_]*const Expr{
        &working_group, &.{ .NotEquals = .{ .key = "scmResourceState", .value = .{ .string = "untracked" } } },
    }) };
    const discard_allowed = Expr{ .Or = @constCast(&[_]*const Expr{ &tracked, &.{ .Not = "gitFreshRepository" } }) };
    const discard_visible = Expr{ .And = @constCast(&[_]*const Expr{ &git_provider, &discard_groups, &discard_allowed }) };
    const file_groups = Expr{ .Or = @constCast(&[_]*const Expr{ &stage_groups, &staged_group }) };
    const show_file = Expr{ .And = @constCast(&[_]*const Expr{ &git_provider, &file_groups, &.{ .Defined = "config.git.showInlineOpenFileAction" } }) };
    const file_visible = Expr{ .And = @constCast(&[_]*const Expr{ &show_file, &.{ .Defined = "config.git.openDiffOnClick" } }) };
    const change_visible = Expr{ .And = @constCast(&[_]*const Expr{ &show_file, &.{ .Not = "config.git.openDiffOnClick" } }) };

    fn ResourceCommand(comptime action: scm.ResourceAction) type {
        return struct {
            fn run(context: *anyopaque, accessor: ServicesAccessor) !void {
                const self: *CommandContribution = @ptrCast(@alignCast(context));
                const uri = try activeUri(accessor) orelse return;
                const resource = try self.getSCMResource(uri) orelse return;
                const group = resource.resource_group.id;
                switch (action) {
                    .unstage => if (!matchesResourceGroup(group, "index")) return,
                    .discard => if (!matchesResourceGroup(group, "working") and !matchesResourceGroup(group, "untracked")) return,
                    else => {},
                }
                self.runResourceAction(action, resource);
            }

            fn runWithArgument(context: *anyopaque, accessor: ServicesAccessor, argument: CommandArgument) !void {
                const self: *CommandContribution = @ptrCast(@alignCast(context));
                if (action == .open_file) {
                    if (argument.as(std.Uri)) |uri| return self.openFileUri(accessor, uri.*);
                }
                if (action == .open_change) {
                    if (argument.as(std.Uri)) |uri| {
                        self.runResourceAction(action, try self.getSCMResource(uri.*) orelse return);
                        return;
                    }
                }
                self.runResourceAction(action, argument.as(scm.ISCMResource) orelse return error.InvalidArgument);
            }
        };
    }

    fn resourceAction(self: *CommandContribution, comptime action: scm.ResourceAction, id: []const u8, title: []const u8, icon: []const u8, comptime when: *const Expr) platform_actions.Action2 {
        return .{
            .command = .{ .id = id, .title = title, .category = "Git", .icon = icon, .precondition = if (action == .open_file) null else &not_operation },
            .menus = &.{.{ .id = platform_actions.menu_ids.SCMResourceContext, .group = "inline", .order = if (action == .open_file) 1 else 2, .when = when }},
            .context = self,
            .run_fn = ResourceCommand(action).run,
            .run_with_argument_fn = ResourceCommand(action).runWithArgument,
        };
    }

    pub fn openActions(self: *CommandContribution) [6]platform_actions.Action2 {
        var change = platform_actions.Action2{
            .command = .{ .id = "git.openChange", .title = "Open Change", .category = "Source Control", .precondition = &git_command_visible },
            .f1 = true,
            .context = self,
            .run_fn = openChange,
        };
        change.command.icon = "compare-changes";
        change.run_with_argument_fn = ResourceCommand(.open_change).runWithArgument;
        change.menus = &.{.{ .id = platform_actions.menu_ids.SCMResourceContext, .group = "inline", .order = 1, .when = &change_visible, .omit_precondition = true }};
        var file = platform_actions.Action2{
            .command = .{ .id = "git.openFile", .title = "Open File", .category = "Source Control", .precondition = &git_command_visible },
            .f1 = true,
            .context = self,
            .run_fn = openFile,
        };
        file.run_with_argument_fn = ResourceCommand(.open_file).runWithArgument;
        return .{
            change,
            file,
            self.resourceAction(.open_file, "git.openFile2", "Open File", "go-to-file", &file_visible),
            self.resourceAction(.stage, "git.stage", "Stage Changes", "add", &stage_visible),
            self.resourceAction(.unstage, "git.unstage", "Unstage Changes", "remove", &staged_group_visible),
            self.resourceAction(.discard, "git.clean", "Discard Changes", "discard", &discard_visible),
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
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < trimmed.len) {
        const rest = trimmed[index..];
        if (std.mem.startsWith(u8, rest, "/.")) {
            try out.appendSlice(allocator, replacement);
            index += 2;
        } else if (std.mem.startsWith(u8, rest, "..")) {
            try out.appendSlice(allocator, replacement);
            index += 2;
        } else if (std.mem.startsWith(u8, rest, ".lock/")) {
            try out.appendSlice(allocator, replacement);
            index += ".lock/".len;
        } else if (std.mem.eql(u8, rest, ".lock")) {
            try out.appendSlice(allocator, replacement);
            index += ".lock".len;
        } else if (rest.len == 1 and (rest[0] == '/' or rest[0] == '.' or rest[0] == ']')) {
            try out.appendSlice(allocator, replacement);
            index += 1;
        } else if (index == 0 and rest[0] == '.') {
            try out.appendSlice(allocator, replacement);
            index += 1;
        } else if (std.ascii.isWhitespace(rest[0]) or rest[0] == '~' or rest[0] == '^' or rest[0] == ':' or rest[0] == '\\' or rest[0] == '*' or rest[0] == '[') {
            try out.appendSlice(allocator, replacement);
            index += 1;
        } else {
            try out.append(allocator, rest[0]);
            index += 1;
        }
    }
    return out.toOwnedSlice(allocator);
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
