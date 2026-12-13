// Port of `vscode/extensions/git/src/historyProvider.ts` (read-only subset).
//
// Terminal adaptations:
// - The provider is backed by the mirrored `Repository`/`git.zig` instead of
//   the extension host RPC and `Repository.log`/`getMergeBase`/... are
//   synchronous for standalone callers; live pages and the ref picker capture a detached
//   Git reader for the existing WorkerIo executor.
// - File decorations, avatars, emoji expansion, markdown tooltips and the
//   chat-context methods are not ported; the Graph pane builds its own plain
//   hover content from the returned history items.
// - History item refs carry `RefIcon` tags instead of `ThemeIcon`/`URI`.
// - `resolveHistoryItem` is not needed by the terminal Graph; the reveal path
//   loads more pages instead.
const std = @import("std");
const Allocator = std.mem.Allocator;
const observableModule = @import("../../../vs/base/common/observableInternal/observables/observableValue.zig");
const observableDebug = @import("../../../vs/base/common/observableInternal/debugName.zig");
const git_browser = @import("../../../vs/workbench/contrib/git/browser/gitService.zig");
const git_common = @import("../../../vs/workbench/contrib/git/common/gitService.zig");
const scm_history = @import("../../../vs/workbench/contrib/scm/common/history.zig");
const util = @import("./util.zig");
const Git = @import("./git.zig").Git;

const CancellationToken = git_common.CancellationToken;

pub const GitHistoryProvider = struct {
    allocator: Allocator,
    repository: *git_browser.GitRepository,
    interface_value: scm_history.ISCMHistoryProvider,

    history_item_refs: std.ArrayList(scm_history.ISCMHistoryItemRef),
    ref_observable: *observableModule.ObservableValue(?scm_history.ISCMHistoryItemRef, void),
    remote_ref_observable: *observableModule.ObservableValue(?scm_history.ISCMHistoryItemRef, void),
    base_ref_observable: *observableModule.ObservableValue(?scm_history.ISCMHistoryItemRef, void),
    ref_changes_observable: *observableModule.ObservableValue(scm_history.ISCMHistoryItemRefsChangeEvent, void),

    commit_short_hash_length: usize = 7,
    branch_sort_order: git_common.GitRefSort = .committerdate,
    git: ?*Git = null,
    last_head_name: ?[]u8 = null,
    last_error: ?anyerror = null,

    pub fn create(
        allocator: Allocator,
        repository: *git_browser.GitRepository,
    ) !*GitHistoryProvider {
        return createWithSource(allocator, repository, false);
    }

    pub fn createWithSource(allocator: Allocator, repository: *git_browser.GitRepository, hosted: bool) !*GitHistoryProvider {
        const self = try allocator.create(GitHistoryProvider);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .repository = repository,
            .interface_value = undefined,
            .history_item_refs = .empty,
            .ref_observable = undefined,
            .remote_ref_observable = undefined,
            .base_ref_observable = undefined,
            .ref_changes_observable = undefined,
        };
        self.ref_observable = try observableModule.ObservableValue(?scm_history.ISCMHistoryItemRef, void).init(allocator, observableDebug.DebugNameData.init(null, "GitHistoryProvider.historyItemRef", null), null, refsEqual, null);
        errdefer self.ref_observable.destroy();
        self.remote_ref_observable = try observableModule.ObservableValue(?scm_history.ISCMHistoryItemRef, void).init(allocator, observableDebug.DebugNameData.init(null, "GitHistoryProvider.historyItemRemoteRef", null), null, refsEqual, null);
        errdefer self.remote_ref_observable.destroy();
        self.base_ref_observable = try observableModule.ObservableValue(?scm_history.ISCMHistoryItemRef, void).init(allocator, observableDebug.DebugNameData.init(null, "GitHistoryProvider.historyItemBaseRef", null), null, refsEqual, null);
        errdefer self.base_ref_observable.destroy();
        self.ref_changes_observable = try observableModule.ObservableValue(scm_history.ISCMHistoryItemRefsChangeEvent, void).init(allocator, observableDebug.DebugNameData.init(null, "GitHistoryProvider.historyItemRefChanges", null), .{}, refChangesEqual, null);
        errdefer self.ref_changes_observable.destroy();
        self.ref_observable.dispose_value = disposeRef;
        self.remote_ref_observable.dispose_value = disposeRef;
        self.base_ref_observable.dispose_value = disposeRef;
        self.ref_changes_observable.dispose_value = disposeRefChanges;
        self.interface_value = .{
            .context = self,
            .history_item_ref = self.ref_observable.observable(),
            .history_item_remote_ref = self.remote_ref_observable.observable(),
            .history_item_base_ref = self.base_ref_observable.observable(),
            .history_item_ref_changes = self.ref_changes_observable.observable(),
            .provide_history_item_refs_fn = provideHistoryItemRefsThunk,
            .provide_history_items_fn = provideHistoryItemsThunk,
            .provide_history_item_changes_fn = provideHistoryItemChangesThunk,
            .resolve_history_item_refs_common_ancestor_fn = resolveCommonAncestorThunk,
        };
        if (!hosted) _ = self.refreshRefs(true) catch |err| {
            self.last_error = err;
        };
        return self;
    }

    pub fn destroy(self: *GitHistoryProvider) void {
        self.clearState();
        self.ref_observable.destroy();
        self.remote_ref_observable.destroy();
        self.base_ref_observable.destroy();
        self.ref_changes_observable.destroy();
        self.history_item_refs.deinit(self.allocator);
        if (self.last_head_name) |value| self.allocator.free(value);
        self.allocator.destroy(self);
    }

    pub fn interface(self: *GitHistoryProvider) *scm_history.ISCMHistoryProvider {
        return &self.interface_value;
    }

    pub fn setCommitShortHashLength(self: *GitHistoryProvider, length: usize) void {
        self.commit_short_hash_length = @max(length, 1);
    }

    pub fn lastError(self: *const GitHistoryProvider) ?anyerror {
        return self.last_error;
    }

    fn clearState(self: *GitHistoryProvider) void {
        self.ref_observable.set(null, null, null);
        self.remote_ref_observable.set(null, null, null);
        self.base_ref_observable.set(null, null, null);
        self.ref_changes_observable.set(.{}, null, {});
        for (self.history_item_refs.items) |*ref| ref.deinit(self.allocator);
        self.history_item_refs.clearRetainingCapacity();
    }

    pub fn acceptCurrentRefs(context: *anyopaque, refs: [3]?scm_history.ISCMHistoryItemRef) !void {
        const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
        var copies: [3]?scm_history.ISCMHistoryItemRef = @splat(null);
        errdefer for (&copies) |*copy| {
            if (copy.*) |*item| item.deinit(self.allocator);
        };
        for (refs, &copies) |ref, *copy| {
            if (ref) |item| copy.* = try item.clone(self.allocator);
        }
        self.setCurrentRefs(copies[0], copies[1], copies[2]);
    }

    pub fn acceptRefChanges(context: *anyopaque, change: scm_history.ISCMHistoryItemRefsChangeEvent) !void {
        const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
        self.ref_changes_observable.set(try cloneRefChanges(self.allocator, change.added, change.removed, change.modified, change.silent), null, {});
    }

    fn setCurrentRefs(
        self: *GitHistoryProvider,
        current: ?scm_history.ISCMHistoryItemRef,
        remote: ?scm_history.ISCMHistoryItemRef,
        base: ?scm_history.ISCMHistoryItemRef,
    ) void {
        setRefValue(self.ref_observable, current, self.allocator);
        setRefValue(self.remote_ref_observable, remote, self.allocator);
        setRefValue(self.base_ref_observable, base, self.allocator);
    }

    /// Re-reads refs and the current/remote/base history refs. Emits the
    /// upstream `historyItemRefChanges` delta; returns whether anything changed.
    pub fn refreshRefs(self: *GitHistoryProvider, silent: bool) !bool {
        if (self.repository.stateRef().head == null) return self.applyRefs(&.{}, .query, silent);
        const fetched = try self.repository.getRefs(self.allocator, .{}, CancellationToken.None);
        defer git_common.freeGitRefs(self.allocator, fetched);
        return self.applyRefs(fetched, .query, silent);
    }

    pub const BranchBase = union(enum) {
        query,
        captured: ?git_common.GitBranch,
    };

    /// Install refs read by an automatic status operation without doing
    /// process I/O on the window thread. The captured values are borrowed.
    pub fn applyRefs(self: *GitHistoryProvider, fetched: []const git_common.GitRef, branch_base: BranchBase, silent: bool) !bool {
        const head = self.repository.stateRef().head orelse {
            const had_refs = self.history_item_refs.items.len > 0 or self.ref_observable.get() != null;
            self.clearState();
            if (self.last_head_name) |value| {
                self.allocator.free(value);
                self.last_head_name = null;
            }
            return had_refs;
        };

        var new_refs: std.ArrayList(scm_history.ISCMHistoryItemRef) = .empty;
        errdefer {
            for (new_refs.items) |*ref| ref.deinit(self.allocator);
            new_refs.deinit(self.allocator);
        }
        for (fetched) |reference| {
            const item_ref = try toHistoryItemRef(self.allocator, reference, self.commit_short_hash_length);
            try new_refs.append(self.allocator, item_ref);
        }
        util.sortHistoryItemRefs(new_refs.items);

        var delta = try util.deltaHistoryItemRefs(self.allocator, self.history_item_refs.items, new_refs.items);
        defer delta.deinit();

        const local = try self.buildCurrentRef(head);
        var local_owned = true;
        errdefer if (local_owned) {
            if (local) |value| {
                var ref = value;
                ref.deinit(self.allocator);
            }
        };
        const remote = try self.buildRemoteRef(head, new_refs.items);
        var remote_owned = true;
        errdefer if (remote_owned) {
            if (remote) |value| {
                var ref = value;
                ref.deinit(self.allocator);
            }
        };
        const base = try self.buildBaseRef(head, &delta, branch_base);
        var base_owned = true;
        errdefer if (base_owned) {
            if (base) |value| {
                var ref = value;
                ref.deinit(self.allocator);
            }
        };

        const changed_current = !refsEqual(self.ref_observable.get(), local) or
            !refsEqual(self.remote_ref_observable.get(), remote) or
            !refsEqual(self.base_ref_observable.get(), base);
        const changed_delta = delta.added.items.len > 0 or delta.removed.items.len > 0 or delta.modified.items.len > 0;

        // Clone the delta payload before mutating provider state so an
        // allocation failure leaves the previous generation untouched.
        var change_event: ?scm_history.ISCMHistoryItemRefsChangeEvent = null;
        if (changed_delta) change_event = try cloneRefChanges(self.allocator, delta.added.items, delta.removed.items, delta.modified.items, silent);
        errdefer if (change_event) |event| disposeRefChanges(null, self.allocator, event);

        // Replace the provider state before publishing the delta so a delta
        // subscriber observes the new current refs, matching upstream.
        var old_refs = self.history_item_refs;
        self.history_item_refs = new_refs;
        new_refs = .empty;

        self.setCurrentRefs(local, remote, base);
        local_owned = false;
        remote_owned = false;
        base_owned = false;

        if (change_event) |event| {
            self.ref_changes_observable.set(event, null, {});
            change_event = null;
        }

        for (old_refs.items) |*ref| ref.deinit(self.allocator);
        old_refs.deinit(self.allocator);
        new_refs.deinit(self.allocator);

        return changed_delta or changed_current;
    }

    fn buildCurrentRef(
        self: *GitHistoryProvider,
        head: git_common.GitBranch,
    ) !?scm_history.ISCMHistoryItemRef {
        const revision = head.ref.commit;
        if (head.ref.name) |name| {
            const id = try std.fmt.allocPrint(self.allocator, "refs/heads/{s}", .{name});
            errdefer self.allocator.free(id);
            const owned_name = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(owned_name);
            const owned_revision = if (revision) |value| try self.allocator.dupe(u8, value) else null;
            errdefer if (owned_revision) |value| self.allocator.free(value);
            return .{
                .id = id,
                .name = owned_name,
                .revision = owned_revision,
                .icon = .head,
            };
        }
        // Detached commit.
        const commit = revision orelse return null;
        const id = try self.allocator.dupe(u8, commit);
        errdefer self.allocator.free(id);
        const name = try self.allocator.dupe(u8, commit);
        errdefer self.allocator.free(name);
        const owned_revision = try self.allocator.dupe(u8, commit);
        errdefer self.allocator.free(owned_revision);
        return .{ .id = id, .name = name, .revision = owned_revision, .icon = .head };
    }

    fn buildRemoteRef(
        self: *GitHistoryProvider,
        head: git_common.GitBranch,
        refs: []const scm_history.ISCMHistoryItemRef,
    ) !?scm_history.ISCMHistoryItemRef {
        const upstream = head.upstream orelse return null;
        const is_local = std.mem.eql(u8, upstream.remote, ".");
        const id = if (is_local)
            try std.fmt.allocPrint(self.allocator, "refs/heads/{s}", .{upstream.name})
        else
            try std.fmt.allocPrint(self.allocator, "refs/remotes/{s}/{s}", .{ upstream.remote, upstream.name });
        errdefer self.allocator.free(id);
        const name = if (is_local)
            try self.allocator.dupe(u8, upstream.name)
        else
            try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ upstream.remote, upstream.name });
        errdefer self.allocator.free(name);
        var revision = if (upstream.commit) |value| try self.allocator.dupe(u8, value) else null;
        if (revision == null) {
            for (refs) |reference| {
                if (!std.mem.eql(u8, reference.id, id)) continue;
                if (reference.revision) |value| revision = try self.allocator.dupe(u8, value);
                break;
            }
        }
        return .{
            .id = id,
            .name = name,
            .revision = revision,
            .icon = if (is_local) .branch else .remote,
        };
    }

    fn buildBaseRef(
        self: *GitHistoryProvider,
        head: git_common.GitBranch,
        delta: *const util.HistoryItemRefDelta,
        branch_base: BranchBase,
    ) !?scm_history.ISCMHistoryItemRef {
        const branch_name = head.ref.name orelse return null;
        const branch_changed = if (self.last_head_name) |last|
            !std.mem.eql(u8, last, branch_name)
        else
            true;

        if (branch_changed) {
            if (self.last_head_name) |last| self.allocator.free(last);
            self.last_head_name = try self.allocator.dupe(u8, branch_name);

            var queried: ?git_common.GitBranch = null;
            defer if (queried) |*branch| branch.deinit(self.allocator);
            const base_branch = (switch (branch_base) {
                .query => blk: {
                    queried = try self.repository.getBranchBase(self.allocator, branch_name);
                    break :blk queried;
                },
                .captured => |branch| branch,
            }) orelse return null;
            const remote = base_branch.ref.remote orelse return null;
            const name = base_branch.ref.name orelse return null;
            const id = try std.fmt.allocPrint(self.allocator, "refs/remotes/{s}/{s}", .{ remote, name });
            errdefer self.allocator.free(id);
            const owned_name = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ remote, name });
            errdefer self.allocator.free(owned_name);
            const revision = if (base_branch.ref.commit) |value| try self.allocator.dupe(u8, value) else null;
            return .{
                .id = id,
                .name = owned_name,
                .revision = revision,
                .icon = .remote,
            };
        }

        // Same branch: update the base revision from a modified ref, like
        // upstream `onDidRunWriteOperation`.
        const base = self.base_ref_observable.get() orelse return null;
        for (delta.modified.items) |modified| {
            if (std.mem.eql(u8, modified.id, base.id)) {
                var copy = try base.clone(self.allocator);
                if (copy.revision) |old| self.allocator.free(old);
                copy.revision = if (modified.revision) |value| try self.allocator.dupe(u8, value) else null;
                return copy;
            }
        }
        var copy = try base.clone(self.allocator);
        errdefer copy.deinit(self.allocator);
        return copy;
    }

    fn provideHistoryItemRefs(
        self: *GitHistoryProvider,
        allocator: Allocator,
        history_item_refs: ?[]const []const u8,
    ) ![]scm_history.ISCMHistoryItemRef {
        return readHistoryItemRefs(self.repository, allocator, history_item_refs, self.branch_sort_order, self.commit_short_hash_length);
    }

    fn readHistoryItemRefs(
        repository: *git_browser.GitRepository,
        allocator: Allocator,
        history_item_refs: ?[]const []const u8,
        sort: git_common.GitRefSort,
        short_hash_length: usize,
    ) ![]scm_history.ISCMHistoryItemRef {
        const refs = try repository.getRefs(allocator, .{ .patterns = history_item_refs orelse &.{}, .sort = sort }, CancellationToken.None);
        defer git_common.freeGitRefs(allocator, refs);

        var result: std.ArrayList(scm_history.ISCMHistoryItemRef) = .empty;
        errdefer freeRefList(allocator, &result);

        try result.ensureTotalCapacity(allocator, refs.len);
        for ([_]git_common.GitRefType{ .head, .remote_head, .tag }) |kind| {
            for (refs) |reference| {
                if (reference.ref_type != kind) continue;
                result.appendAssumeCapacity(try toHistoryItemRef(allocator, reference, short_hash_length));
            }
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn attachGit(self: *GitHistoryProvider, git: *Git) void {
        self.git = git;
        self.interface_value.capture_history_item_refs_fn = captureHistoryItemRefs;
        self.interface_value.capture_history_items_fn = captureHistoryItems;
    }

    const HistoryRead = struct {
        exe: []const u8,
        root: []const u8,
        timeout: std.Io.Timeout,
        max_file_size: usize,
        has_current_ref: bool,
        short_hash_length: usize,
        sort: git_common.GitRefSort,
        options: scm_history.ISCMHistoryOptions = .{},

        fn capture(self: *GitHistoryProvider, allocator: Allocator) !*HistoryRead {
            const git = self.git.?;
            const request = try allocator.create(HistoryRead);
            request.* = .{
                .exe = try allocator.dupe(u8, git.exe),
                .root = try allocator.dupe(u8, self.repository.root_path),
                .timeout = git.timeout,
                .max_file_size = git.max_file_size,
                .has_current_ref = self.ref_observable.get() != null and !git.isDisabled(),
                .short_hash_length = self.commit_short_hash_length,
                .sort = self.branch_sort_order,
            };
            return request;
        }

        fn run(context: *anyopaque, allocator: Allocator, io: std.Io) ![]scm_history.ISCMHistoryItem {
            const request: *HistoryRead = @ptrCast(@alignCast(context));
            return request.read(allocator, io, .items);
        }

        fn runRefs(context: *anyopaque, allocator: Allocator, io: std.Io) ![]scm_history.ISCMHistoryItemRef {
            const request: *HistoryRead = @ptrCast(@alignCast(context));
            return request.read(allocator, io, .refs);
        }

        const Kind = enum { items, refs };

        fn read(request: *HistoryRead, allocator: Allocator, io: std.Io, comptime kind: Kind) ![]switch (kind) {
            .items => scm_history.ISCMHistoryItem,
            .refs => scm_history.ISCMHistoryItemRef,
        } {
            const git = try Git.init(allocator, .{ .git_path = request.exe, .io = io });
            defer git.deinit();
            git.timeout = request.timeout;
            git.max_file_size = request.max_file_size;
            var delegate = git.interface();
            const repository = try git_browser.GitRepository.create(allocator, request.root, .{}, &delegate);
            defer repository.destroy();
            if (kind == .refs) return readHistoryItemRefs(repository, allocator, null, request.sort, request.short_hash_length);
            return readHistoryItems(repository, request.has_current_ref, request.short_hash_length, allocator, request.options);
        }
    };

    fn captureHistoryItemRefs(context: *anyopaque, allocator: Allocator) !scm_history.HistoryItemRefsRequest {
        const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
        return .{ .context = try HistoryRead.capture(self, allocator), .read = HistoryRead.runRefs };
    }

    fn captureHistoryItems(context: *anyopaque, allocator: Allocator, options: scm_history.ISCMHistoryOptions) !scm_history.HistoryItemsRequest {
        const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
        const request = try HistoryRead.capture(self, allocator);
        var captured = options;
        const refs = try allocator.alloc([]const u8, options.history_item_refs.len);
        for (refs, options.history_item_refs) |*ref, source| ref.* = try allocator.dupe(u8, source);
        captured.history_item_refs = refs;
        if (options.filter_text) |filter| captured.filter_text = try allocator.dupe(u8, filter);
        if (options.limit == .id) captured.limit = .{ .id = try allocator.dupe(u8, options.limit.id) };
        request.options = captured;
        return .{ .context = request, .read = HistoryRead.run };
    }

    fn provideHistoryItems(self: *GitHistoryProvider, allocator: Allocator, options: scm_history.ISCMHistoryOptions) ![]scm_history.ISCMHistoryItem {
        return readHistoryItems(self.repository, self.ref_observable.get() != null, self.commit_short_hash_length, allocator, options);
    }

    fn readHistoryItems(repository: *git_browser.GitRepository, has_current_ref: bool, short_hash_length: usize, allocator: Allocator, options: scm_history.ISCMHistoryOptions) ![]scm_history.ISCMHistoryItem {
        if (!has_current_ref) return allocator.alloc(scm_history.ISCMHistoryItem, 0);
        if (options.history_item_refs.len == 0 and !options.all_refs) {
            return allocator.alloc(scm_history.ISCMHistoryItem, 0);
        }

        var ref_names: std.ArrayList([]const u8) = .empty;
        defer ref_names.deinit(allocator);
        var seen = std.StringHashMap(void).init(allocator);
        defer seen.deinit();
        for (options.history_item_refs) |name| {
            if (seen.contains(name)) continue;
            try seen.put(name, {});
            try ref_names.append(allocator, name);
        }

        var range: ?[]u8 = null;
        defer if (range) |value| allocator.free(value);
        var max_entries: ?usize = null;
        switch (options.limit) {
            .none => {},
            .count => |count| max_entries = count,
            .id => |id| {
                const commits = repository.log(allocator, .{
                    .ref_names = &.{id},
                    .max_entries = 1,
                }, CancellationToken.None) catch return allocator.alloc(scm_history.ISCMHistoryItem, 0);
                defer git_common.freeGitCommits(allocator, commits);
                if (commits.len > 0 and commits[0].parents.len > 0) {
                    range = try std.fmt.allocPrint(allocator, "{s}..", .{commits[0].parents[0]});
                } else {
                    range = try allocator.dupe(u8, id);
                }
            },
        }

        const page_size: usize = @max(max_entries orelse 50, 1);
        const log_options = git_common.GitLogOptions{
            .ref_names = ref_names.items,
            .range = range,
            .max_entries = if (range == null) page_size else null,
            .skip = options.skip,
            .short_stats = true,
            .all_refs = options.all_refs and range == null,
        };

        var commits: []git_common.GitCommit = undefined;
        var commits_owned = false;
        if (options.filter_text) |filter_text| {
            const trimmed = std.mem.trim(u8, filter_text, " \t");
            if (trimmed.len > 0) {
                var author_options = log_options;
                author_options.ref_names = null;
                author_options.author = trimmed;
                const author_commits = repository.log(allocator, author_options, CancellationToken.None) catch
                    try allocator.alloc(git_common.GitCommit, 0);
                defer git_common.freeGitCommits(allocator, author_commits);
                var grep_options = log_options;
                grep_options.ref_names = null;
                grep_options.grep = trimmed;
                const grep_commits = repository.log(allocator, grep_options, CancellationToken.None) catch
                    try allocator.alloc(git_common.GitCommit, 0);
                defer git_common.freeGitCommits(allocator, grep_commits);

                var merged = std.array_list.Managed(git_common.GitCommit).init(allocator);
                errdefer {
                    for (merged.items) |*commit| commit.deinit(allocator);
                    merged.deinit();
                }
                var hashes = std.StringHashMap(void).init(allocator);
                defer hashes.deinit();
                for ([_][]git_common.GitCommit{ author_commits, grep_commits }) |source| {
                    for (source) |commit| {
                        if (hashes.contains(commit.hash)) continue;
                        try hashes.put(commit.hash, {});
                        try merged.append(try commit.clone(allocator));
                    }
                }
                commits = try merged.toOwnedSlice();
                commits_owned = true;
                if (commits.len > page_size) {
                    // Keep the first page and free the tail's owned strings; the
                    // array itself is shrunk by moving the kept structs.
                    for (commits[page_size..]) |*commit| commit.deinit(allocator);
                    const kept = try allocator.alloc(git_common.GitCommit, page_size);
                    @memcpy(kept, commits[0..page_size]);
                    allocator.free(commits);
                    commits = kept;
                }
            } else {
                commits = repository.log(allocator, log_options, CancellationToken.None) catch
                    try allocator.alloc(git_common.GitCommit, 0);
                commits_owned = true;
            }
        } else {
            commits = repository.log(allocator, log_options, CancellationToken.None) catch
                try allocator.alloc(git_common.GitCommit, 0);
            commits_owned = true;
        }
        defer if (commits_owned) git_common.freeGitCommits(allocator, commits);

        var items: std.ArrayList(scm_history.ISCMHistoryItem) = .empty;
        errdefer {
            for (items.items) |*item| item.deinit(allocator);
            items.deinit(allocator);
        }
        for (commits) |commit| {
            try items.append(allocator, try commitToHistoryItem(allocator, commit, short_hash_length));
        }
        return items.toOwnedSlice(allocator);
    }

    fn commitToHistoryItem(
        allocator: Allocator,
        commit: git_common.GitCommit,
        short_hash_length: usize,
    ) !scm_history.ISCMHistoryItem {
        const id = try allocator.dupe(u8, commit.hash);
        errdefer allocator.free(id);
        const message = try allocator.dupe(u8, commit.message);
        errdefer allocator.free(message);
        const subject = try allocator.dupe(u8, util.subject(commit.message));
        errdefer allocator.free(subject);
        const author_name = try allocator.dupe(u8, commit.author_name);
        errdefer allocator.free(author_name);
        const author_email = try allocator.dupe(u8, commit.author_email);
        errdefer allocator.free(author_email);
        const display_id = try util.truncate(allocator, commit.hash, short_hash_length);
        errdefer allocator.free(display_id);

        const parents = try allocator.alloc([]const u8, commit.parents.len);
        errdefer allocator.free(parents);
        var parents_owned: usize = 0;
        errdefer for (parents[0..parents_owned]) |parent| allocator.free(parent);
        for (commit.parents, 0..) |parent, index| {
            parents[index] = try allocator.dupe(u8, parent);
            parents_owned = index + 1;
        }

        const references = try resolveHistoryItemRefs(allocator, commit);
        errdefer {
            for (references) |*reference| reference.deinit(allocator);
            if (references.len > 0) allocator.free(references);
        }

        return .{
            .id = id,
            .parent_ids = parents,
            .subject = subject,
            .message = message,
            .display_id = display_id,
            .author = author_name,
            .author_email = author_email,
            .timestamp = if (commit.author_date) |date| date * 1000 else null,
            .statistics = if (commit.short_stat) |stat| .{
                .files = stat.files,
                .insertions = stat.insertions,
                .deletions = stat.deletions,
            } else .{},
            .references = references,
        };
    }

    fn provideHistoryItemChanges(
        self: *GitHistoryProvider,
        allocator: Allocator,
        history_item_id: []const u8,
        history_item_parent_id: ?[]const u8,
    ) ![]scm_history.ISCMHistoryItemChange {
        const diffs = if (history_item_parent_id) |parent|
            try self.repository.diffBetweenWithStats(allocator, parent, history_item_id, null)
        else
            try self.repository.diffRootCommit(allocator, history_item_id);
        defer git_common.freeGitDiffChanges(allocator, diffs);

        var changes = std.array_list.Managed(scm_history.ISCMHistoryItemChange).init(allocator);
        errdefer {
            for (changes.items) |*change| change.deinit(allocator);
            changes.deinit();
        }
        for (diffs) |diff| {
            const path = try allocator.dupe(u8, diff.change.path);
            errdefer allocator.free(path);
            const original = if (diff.change.original_path) |value| try allocator.dupe(u8, value) else null;
            errdefer if (original) |value| allocator.free(value);
            const uris = @import("uri.zig");
            const modified_path = try std.fs.path.join(allocator, &.{ self.repository.root_path, path });
            defer allocator.free(modified_path);
            const original_path = try std.fs.path.join(allocator, &.{ self.repository.root_path, if (diff.change.status == 'R') original orelse path else path });
            defer allocator.free(original_path);
            // The root commit has only added resources; no empty-tree URI is needed.
            const original_uri = if (diff.change.status != 'A' and history_item_parent_id != null)
                try uris.gitUriString(allocator, original_path, history_item_parent_id.?)
            else
                null;
            errdefer if (original_uri) |value| allocator.free(value);
            const modified_uri = if (diff.change.status != 'D') try uris.gitUriString(allocator, modified_path, history_item_id) else null;
            errdefer if (modified_uri) |value| allocator.free(value);
            try changes.append(.{
                .path = path,
                .original_path = original,
                .original_uri = original_uri,
                .modified_uri = modified_uri,
                .status = diff.change.status,
                .insertions = diff.insertions,
                .deletions = diff.deletions,
            });
        }
        return changes.toOwnedSlice();
    }

    fn resolveHistoryItemRefsCommonAncestor(
        self: *GitHistoryProvider,
        allocator: Allocator,
        history_item_refs: []const []const u8,
    ) !?[]u8 {
        if (history_item_refs.len == 0) return null;
        const current = self.ref_observable.get();
        if (history_item_refs.len == 1 and current != null and
            std.mem.eql(u8, history_item_refs[0], current.?.id))
        {
            if (self.remote_ref_observable.get()) |remote| {
                if (try self.repository.mergeBase(allocator, &.{ history_item_refs[0], remote.id })) |ancestor| {
                    return ancestor;
                }
            }
            if (self.base_ref_observable.get()) |base| {
                if (try self.repository.mergeBase(allocator, &.{ history_item_refs[0], base.id })) |ancestor| {
                    return ancestor;
                }
            }
            const commits = self.repository.log(allocator, .{
                .ref_names = &.{"HEAD"},
                .max_parents = 0,
                .max_entries = 1,
            }, CancellationToken.None) catch return null;
            defer git_common.freeGitCommits(allocator, commits);
            if (commits.len > 0) return try allocator.dupe(u8, commits[0].hash);
            return null;
        }
        if (history_item_refs.len > 1) {
            return try self.repository.mergeBase(allocator, history_item_refs);
        }
        return null;
    }
};

fn freeRefList(allocator: Allocator, list: *std.ArrayList(scm_history.ISCMHistoryItemRef)) void {
    for (list.items) |*reference| reference.deinit(allocator);
    list.deinit(allocator);
}

fn toHistoryItemRef(
    allocator: Allocator,
    reference: git_common.GitRef,
    short_hash_length: usize,
) !scm_history.ISCMHistoryItemRef {
    const name = reference.name orelse return error.InvalidRef;
    const revision = reference.commit;
    const id = switch (reference.ref_type) {
        .head => try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{name}),
        .remote_head => try std.fmt.allocPrint(allocator, "refs/remotes/{s}", .{name}),
        .tag => try std.fmt.allocPrint(allocator, "refs/tags/{s}", .{name}),
    };
    errdefer allocator.free(id);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_revision = if (revision) |value| try allocator.dupe(u8, value) else null;
    errdefer if (owned_revision) |value| allocator.free(value);

    var description: ?[]const u8 = null;
    if (revision) |value| {
        const description_prefix: []const u8 = switch (reference.ref_type) {
            .remote_head => "Remote branch at ",
            .tag => "Tag at ",
            .head => "",
        };
        const short = try util.truncate(allocator, value, short_hash_length);
        defer allocator.free(short);
        if (description_prefix.len > 0) {
            description = try std.fmt.allocPrint(allocator, "{s}{s}", .{ description_prefix, short });
        } else {
            description = try allocator.dupe(u8, short);
        }
    }
    errdefer if (description) |value| allocator.free(value);

    const category: ?[]const u8 = try allocator.dupe(u8, switch (reference.ref_type) {
        .head => "branches",
        .remote_head => "remote branches",
        .tag => "tags",
    });
    errdefer if (category) |value| allocator.free(value);
    const icon: scm_history.RefIcon = switch (reference.ref_type) {
        .head => .branch,
        .remote_head => .remote,
        .tag => .tag,
    };
    return .{
        .id = id,
        .name = owned_name,
        .revision = owned_revision,
        .description = description,
        .category = category,
        .icon = icon,
    };
}

fn resolveHistoryItemRefs(
    allocator: Allocator,
    commit: git_common.GitCommit,
) ![]scm_history.ISCMHistoryItemRef {
    var refs: std.ArrayList(scm_history.ISCMHistoryItemRef) = .empty;
    errdefer freeRefList(allocator, &refs);

    for (commit.ref_names) |raw| {
        if (std.mem.eql(u8, raw, "refs/remotes/origin/HEAD")) continue;
        if (std.mem.startsWith(u8, raw, "HEAD -> refs/heads/")) {
            const name = raw["HEAD -> refs/heads/".len..];
            try appendResolvedRef(allocator, &refs, try allocator.dupe(u8, raw["HEAD -> ".len..]), name, "branches", .head, commit.hash);
        } else if (std.mem.startsWith(u8, raw, "refs/heads/")) {
            const name = raw["refs/heads/".len..];
            try appendResolvedRef(allocator, &refs, try allocator.dupe(u8, raw), name, "branches", .branch, commit.hash);
        } else if (std.mem.startsWith(u8, raw, "refs/remotes/")) {
            const name = raw["refs/remotes/".len..];
            try appendResolvedRef(allocator, &refs, try allocator.dupe(u8, raw), name, "remote branches", .remote, commit.hash);
        } else if (std.mem.startsWith(u8, raw, "tag: refs/tags/")) {
            const name = raw["tag: refs/tags/".len..];
            try appendResolvedRef(allocator, &refs, try allocator.dupe(u8, raw["tag: ".len..]), name, "tags", .tag, commit.hash);
        }
    }
    std.sort.insertion(scm_history.ISCMHistoryItemRef, refs.items, {}, refLessThan);
    return refs.toOwnedSlice(allocator);
}

fn appendResolvedRef(
    allocator: Allocator,
    refs: *std.ArrayList(scm_history.ISCMHistoryItemRef),
    id: []u8,
    name: []const u8,
    category: []const u8,
    icon: scm_history.RefIcon,
    revision: []const u8,
) !void {
    errdefer allocator.free(id);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_revision = try allocator.dupe(u8, revision);
    errdefer allocator.free(owned_revision);
    const owned_category = try allocator.dupe(u8, category);
    errdefer allocator.free(owned_category);
    try refs.append(allocator, .{
        .id = id,
        .name = owned_name,
        .revision = owned_revision,
        .category = owned_category,
        .icon = icon,
    });
}

fn refLessThan(_: void, a: scm_history.ISCMHistoryItemRef, b: scm_history.ISCMHistoryItemRef) bool {
    const a_order = refOrder(a);
    const b_order = refOrder(b);
    if (a_order != b_order) return a_order < b_order;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn refOrder(reference: scm_history.ISCMHistoryItemRef) usize {
    if (std.mem.startsWith(u8, reference.id, "refs/heads/")) return 1;
    if (std.mem.startsWith(u8, reference.id, "refs/remotes/")) return 2;
    if (std.mem.startsWith(u8, reference.id, "refs/tags/")) return 3;
    return 99;
}

fn refsEqual(a: ?scm_history.ISCMHistoryItemRef, b: ?scm_history.ISCMHistoryItemRef) bool {
    if (a == null or b == null) return a == null and b == null;
    const left = a.?;
    const right = b.?;
    if (!std.mem.eql(u8, left.id, right.id)) return false;
    if (!std.mem.eql(u8, left.name, right.name)) return false;
    if (!optionalStringEql(left.revision, right.revision)) return false;
    if (!optionalStringEql(left.category, right.category)) return false;
    if (!optionalStringEql(left.description, right.description)) return false;
    if (!optionalStringEql(left.color, right.color)) return false;
    return std.meta.eql(left.icon, right.icon);
}

fn optionalStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn refSliceEqual(a: []const scm_history.ISCMHistoryItemRef, b: []const scm_history.ISCMHistoryItemRef) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!refsEqual(left, right)) return false;
    return true;
}

fn refChangesEqual(a: scm_history.ISCMHistoryItemRefsChangeEvent, b: scm_history.ISCMHistoryItemRefsChangeEvent) bool {
    return a.silent == b.silent and
        refSliceEqual(a.added, b.added) and
        refSliceEqual(a.removed, b.removed) and
        refSliceEqual(a.modified, b.modified);
}

fn setRefValue(
    obs: *observableModule.ObservableValue(?scm_history.ISCMHistoryItemRef, void),
    value: ?scm_history.ISCMHistoryItemRef,
    allocator: Allocator,
) void {
    if (refsEqual(obs.get(), value)) {
        if (value) |ref| {
            var copy = ref;
            copy.deinit(allocator);
        }
        return;
    }
    obs.set(value, null, null);
}

fn disposeRef(_: ?*anyopaque, allocator: Allocator, value: ?scm_history.ISCMHistoryItemRef) void {
    if (value) |ref| {
        var copy = ref;
        copy.deinit(allocator);
    }
}

fn cloneRefSlice(
    allocator: Allocator,
    refs: []const scm_history.ISCMHistoryItemRef,
) ![]scm_history.ISCMHistoryItemRef {
    if (refs.len == 0) return &.{};
    const result = try allocator.alloc(scm_history.ISCMHistoryItemRef, refs.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |*ref| ref.deinit(allocator);
        allocator.free(result);
    }
    for (refs, 0..) |ref, index| {
        result[index] = try ref.clone(allocator);
        initialized += 1;
    }
    return result;
}

fn cloneRefChanges(
    allocator: Allocator,
    added: []const scm_history.ISCMHistoryItemRef,
    removed: []const scm_history.ISCMHistoryItemRef,
    modified: []const scm_history.ISCMHistoryItemRef,
    silent: bool,
) !scm_history.ISCMHistoryItemRefsChangeEvent {
    const added_copy = try cloneRefSlice(allocator, added);
    errdefer freeRefSlice(allocator, added_copy);
    const removed_copy = try cloneRefSlice(allocator, removed);
    errdefer freeRefSlice(allocator, removed_copy);
    const modified_copy = try cloneRefSlice(allocator, modified);
    errdefer freeRefSlice(allocator, modified_copy);
    return .{ .added = added_copy, .removed = removed_copy, .modified = modified_copy, .silent = silent };
}

fn freeRefSlice(allocator: Allocator, refs: []const scm_history.ISCMHistoryItemRef) void {
    for (@constCast(refs)) |*ref| ref.deinit(allocator);
    if (refs.len > 0) allocator.free(@constCast(refs));
}

fn disposeRefChanges(_: ?*anyopaque, allocator: Allocator, event: scm_history.ISCMHistoryItemRefsChangeEvent) void {
    freeRefSlice(allocator, event.added);
    freeRefSlice(allocator, event.removed);
    freeRefSlice(allocator, event.modified);
}

fn provideHistoryItemRefsThunk(
    context: *anyopaque,
    allocator: Allocator,
    history_item_refs: ?[]const []const u8,
) anyerror![]scm_history.ISCMHistoryItemRef {
    const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
    return self.provideHistoryItemRefs(allocator, history_item_refs);
}

fn provideHistoryItemsThunk(
    context: *anyopaque,
    allocator: Allocator,
    options: scm_history.ISCMHistoryOptions,
) anyerror![]scm_history.ISCMHistoryItem {
    const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
    return self.provideHistoryItems(allocator, options);
}

fn provideHistoryItemChangesThunk(
    context: *anyopaque,
    allocator: Allocator,
    history_item_id: []const u8,
    history_item_parent_id: ?[]const u8,
) anyerror![]scm_history.ISCMHistoryItemChange {
    const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
    return self.provideHistoryItemChanges(allocator, history_item_id, history_item_parent_id);
}

fn resolveCommonAncestorThunk(
    context: *anyopaque,
    allocator: Allocator,
    history_item_refs: []const []const u8,
) anyerror!?[]u8 {
    const self: *GitHistoryProvider = @ptrCast(@alignCast(context));
    return self.resolveHistoryItemRefsCommonAncestor(allocator, history_item_refs);
}
