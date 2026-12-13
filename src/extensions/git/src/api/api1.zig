// Port of vscode/extensions/git/src/api/api1.ts. Values crossing into a
// JavaScript consumer are snapshots of the same native repository objects.
const std = @import("std");
const Model = @import("../model.zig").Model;
const Repository = @import("../repository.zig").Repository;
const Change = @import("../git.zig").GitChange;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const ApiChange = struct {
    path: []const u8,
    original: ?[]const u8,
    status: u8,

    fn fromChange(change: Change, staged: bool) ApiChange {
        const status: u8 = if (change.conflict) |pair| blk: {
            for ([_][]const u8{ "AU", "UA", "DU", "UD", "AA", "DD", "UU" }, 12..) |code, i|
                if (std.mem.eql(u8, &pair, code)) break :blk @intCast(i);
            break :blk 18;
        } else if (staged) switch (change.status) {
            'A' => 1,
            'D' => 2,
            'R' => 3,
            'C' => 4,
            else => 0,
        } else switch (change.status) {
            'D' => 6,
            '?' => 7,
            '!' => 8,
            'A' => 9,
            'R' => 10,
            'T' => 11,
            else => 5,
        };
        return .{ .path = change.path, .original = change.original_path, .status = status };
    }
};

fn changes(a: Allocator, first: []const Change, other: []const Change, staged: bool) ![]ApiChange {
    const result = try a.alloc(ApiChange, first.len + other.len);
    for (first, 0..) |entry, i| result[i] = ApiChange.fromChange(entry, staged);
    for (other, first.len..) |entry, i| result[i] = ApiChange.fromChange(entry, false);
    return result;
}

pub fn repositoryState(a: Allocator, repository: *Repository) !Value {
    const state = repository.repository.stateRef();
    const mode = repository.untrackedMode();
    const data = .{
        .root = repository.root,
        .input = if (repository.input) |input| input.value() else "",
        .HEAD = state.head,
        .remotes = state.remotes,
        .submodules = state.submodules,
        .worktrees = state.worktrees,
        .isWorktree = state.is_worktree,
        .mergeChanges = try changes(a, state.merge_changes, &.{}, false),
        .indexChanges = try changes(a, state.index_changes, &.{}, true),
        .workingTreeChanges = try changes(a, state.working_tree_changes, if (mode == .mixed) state.untracked_changes else &.{}, false),
        .untrackedChanges = try changes(a, if (mode == .separate) state.untracked_changes else &.{}, &.{}, false),
    };
    return std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, data, .{}), .{});
}

pub fn snapshot(a: Allocator, model: *Model) !Value {
    var repos = std.json.Array.init(a);
    for (model.repositories()) |repo| try repos.append(try repositoryState(a, repo));
    var result: Value = .{ .object = .empty };
    try result.object.put(a, "repositories", .{ .array = repos });
    try result.object.put(a, "enabled", .{ .bool = model.workspace_binding != null and (if (model.configuration_service) |c| c.getBool("git.enabled", true) else true) and (if (model.git) |cli| !cli.isDisabled() else true) });
    try result.object.put(a, "path", .{ .string = if (model.git) |cli| cli.exe else "git" });
    return result;
}

const git = @import("../git.zig");
const Method = enum {
    getRefs,
    getBranches,
    getBranch,
    getBranchBase,
    getMergeBase,
    log,
    getCommit,
    buffer,
    show,
    hashObject,
    add,
    revert,
    setInput,
    diff,
    diffWith,
    diffIndexWith,
    diffBetween,
    diffBetweenPatch,
    diffBlobs,
    diffWithHEADShortStats,
    diffIndexWithHEADShortStats,
    diffBetweenWithStats,
    diffBetweenWithStats2,
};

const Options = struct {
    ref: ?[]const u8 = null,
    other: ?[]const u8 = null,
    path: ?[]const u8 = null,
    paths: []const []const u8 = &.{},
    data: ?[]const u8 = null,
    cached: bool = false,
    patterns: []const []const u8 = &.{},
    count: ?usize = null,
    sort: ?git.GitRefSort = null,
    contains: ?[]const u8 = null,
    remote: bool = false,
    range: ?[]const u8 = null,
    refNames: ?[]const []const u8 = null,
    maxEntries: ?usize = null,
    shortStats: bool = false,
    sortByAuthorDate: bool = false,
    reverse: bool = false,
    skip: ?usize = null,
    maxParents: ?usize = null,
    author: ?[]const u8 = null,
    grep: ?[]const u8 = null,
};

fn json(a: Allocator, data: anytype) !Value {
    return std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, data, .{}), .{});
}

fn checkRevision(ref: []const u8) !void {
    if (std.mem.startsWith(u8, ref, "-") or std.mem.indexOfAny(u8, ref, "\x00\r\n") != null)
        return error.InvalidGitReference;
}

/// The extension-host command supplies a repository identity and a typed
/// operation. Revisions are data, never additional command-line switches.
pub fn invoke(a: Allocator, repo: *Repository, name: []const u8, args: Value) !Value {
    const method = std.meta.stringToEnum(Method, name) orelse return error.InvalidArguments;
    const opts = try std.json.parseFromValueLeaky(Options, a, args, .{ .ignore_unknown_fields = true });
    for ([_]?[]const u8{ opts.ref, opts.other, opts.contains, opts.range }) |maybe| if (maybe) |ref| try checkRevision(ref);
    if (opts.refNames) |names| for (names) |ref| try checkRevision(ref);
    if (opts.path) |path| if (!git.isSafeRelativePath(path)) return error.InvalidPath;
    for (opts.paths) |path| if (!git.isSafeRelativePath(path)) return error.InvalidPath;

    const root = repo.root;
    const source = repo.git orelse return error.NoGit;
    const cli = try git.Git.init(a, .{ .io = source.io, .git_path = source.exe });
    defer cli.deinit();
    cli.max_file_size = source.max_file_size;
    cli.timeout = source.timeout;
    const ref = opts.ref orelse "";
    const other = opts.other orelse "";
    switch (method) {
        .setInput => {
            const input = repo.input orelse return error.NoRepository;
            input.setValue(opts.data orelse return error.InvalidArguments, false);
            return .null;
        },
        .getRefs, .getBranches => {
            const refs = try cli.getRefs(a, root, .{ .patterns = opts.patterns, .sort = opts.sort, .count = opts.count, .contains = opts.contains }, .None);
            if (method == .getRefs) return json(a, refs);
            var n: usize = 0;
            for (refs) |entry| {
                if (entry.ref_type != .head and !(entry.ref_type == .remote_head and opts.remote)) continue;
                refs[n] = entry;
                n += 1;
            }
            return json(a, refs[0..n]);
        },
        .getBranch => return json(a, (try cli.getBranch(a, root, ref)) orelse return error.BranchNotFound),
        .getBranchBase => return json(a, try cli.getBranchBase(a, root, ref)),
        .getMergeBase => return json(a, try cli.mergeBase(a, root, &.{ ref, other })),
        .log, .getCommit => {
            const commits = try cli.log(a, root, if (method == .getCommit)
                .{ .max_entries = 1, .ref_names = &.{ref}, .short_stats = true }
            else
                .{
                    .max_entries = opts.maxEntries,
                    .skip = opts.skip,
                    .short_stats = opts.shortStats,
                    .ref_names = opts.refNames,
                    .range = opts.range,
                    .author = opts.author,
                    .grep = opts.grep,
                    .max_parents = opts.maxParents,
                    .sort_by_author_date = opts.sortByAuthorDate,
                    .path = opts.path,
                    .reverse = opts.reverse,
                }, .None);
            if (method == .log) return json(a, commits);
            if (commits.len == 0) return error.CommitNotFound;
            return json(a, commits[0]);
        },
        .buffer, .show => {
            const bytes = try cli.readGitBuffer(root, ref, opts.path orelse return error.InvalidPath);
            const encoder = std.base64.standard.Encoder;
            return .{ .string = encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes) };
        },
        .hashObject => return .{ .string = try cli.hashObject(root, opts.data orelse return error.InvalidArguments) },
        .add, .revert => {
            const head = repo.repository.stateRef().head;
            try repo.runResourceAction(if (method == .add) .stage else if (head == null or head.?.ref.commit == null) .unstage_unborn else .unstage, opts.paths);
            try repo.refresh();
            return .null;
        },
        else => {
            const short = method == .diffWithHEADShortStats or method == .diffIndexWithHEADShortStats;
            const stats = method == .diffBetweenWithStats or method == .diffBetweenWithStats2;
            const list = stats or (opts.path == null and (method == .diffWith or method == .diffIndexWith or method == .diffBetween));
            const bytes = try cli.diff(root, .{
                .cached = opts.cached or method == .diffIndexWith or method == .diffIndexWithHEADShortStats,
                .ref = switch (method) {
                    .diffBetween, .diffBetweenPatch, .diffBetweenWithStats => try std.fmt.allocPrint(a, "{s}...{s}", .{ ref, other }),
                    .diffWithHEADShortStats, .diffIndexWithHEADShortStats => "HEAD",
                    else => opts.ref,
                },
                .other = if (method == .diffBlobs) other else null,
                .path = opts.path,
                .format = if (short) .shortstat else if (list) .changes else .patch,
            });
            if (short) return json(a, git.parseGitDiffShortStat(bytes));
            if (!list) return .{ .string = if (method == .diffBetween or method == .diffWith or method == .diffIndexWith) std.mem.trim(u8, bytes, " \r\n\t") else bytes };
            var result = std.json.Array.init(a);
            for (try git.parseGitChangesRaw(a, bytes)) |entry| {
                var change = try json(a, ApiChange.fromChange(entry.change, true));
                if (stats) {
                    try change.object.put(a, "insertions", .{ .integer = @intCast(entry.insertions) });
                    try change.object.put(a, "deletions", .{ .integer = @intCast(entry.deletions) });
                }
                try result.append(change);
            }
            return .{ .array = result };
        },
    }
}

const operations = @import("../operation.zig");
pub const Operation = struct {
    operation: operations.Operation,
    request: @import("../repository.zig").OperationRequest,
};

/// The repository queue takes its own copy before the RPC arena expires.
pub fn operation(a: Allocator, repo: *Repository, args: Value) !Operation {
    const Action = enum { merge, mergeAbort, rebase, rebaseAbort, rebaseContinue, checkout, createBranch, createStash, applyStash, popStash, dropStash, commit };
    const opts = try std.json.parseFromValueLeaky(struct {
        action: Action,
        onto: ?[]const u8 = null,
        rebaseMerges: bool = false,
        ref: ?[]const u8 = null,
        name: ?[]const u8 = null,
        checkout: bool = false,
        message: ?[]const u8 = null,
        includeUntracked: bool = false,
        staged: bool = false,
        index: ?usize = null,
        all: ?Value = null,
        amend: bool = false,
        empty: bool = false,
        signoff: bool = false,
        signCommit: ?bool = null,
        noVerify: ?bool = null,
        verbose: bool = false,
        requireUserConfig: bool = true,
        useEditor: bool = false,
    }, a, args, .{});
    if (opts.ref) |ref| try checkRevision(ref);
    if (opts.onto) |onto| try checkRevision(onto);
    return switch (opts.action) {
        .merge => .{ .operation = operations.merge, .request = .{ .merge = opts.ref orelse return error.InvalidArguments } },
        .mergeAbort => .{ .operation = operations.merge_abort, .request = .merge_abort },
        .rebase => .{ .operation = operations.rebase, .request = .{ .rebase = .{ .branch = opts.ref orelse return error.InvalidArguments, .onto = opts.onto, .rebase_merges = opts.rebaseMerges } } },
        .rebaseAbort => .{ .operation = operations.rebase_abort, .request = .rebase_abort },
        .rebaseContinue => .{ .operation = operations.rebase_continue, .request = .rebase_continue },
        .checkout => .{ .operation = operations.checkout(opts.ref), .request = .{ .checkout = .{ .treeish = opts.ref orelse return error.InvalidArguments, .options = .{}, .pull_before_checkout = false } } },
        .createBranch => .{ .operation = operations.branch, .request = .{ .create_branch = .{ .name = opts.name orelse return error.InvalidArguments, .checkout = opts.checkout, .ref = opts.ref } } },
        .createStash => .{ .operation = operations.stash, .request = .{ .stash = .{ .message = opts.message, .include_untracked = opts.includeUntracked, .staged = opts.staged } } },
        .applyStash => .{ .operation = operations.stash, .request = .{ .stash_apply = opts.index } },
        .popStash => .{ .operation = operations.stash, .request = .{ .stash_pop = opts.index } },
        .dropStash => .{ .operation = operations.stash, .request = .{ .stash_drop = opts.index } },
        .commit => blk: {
            const state = repo.repository.stateRef();
            var paths: std.ArrayList([]const u8) = .empty;
            if (opts.all) |all| {
                const tracked = all == .string and std.mem.eql(u8, all.string, "tracked");
                if (all != .bool and !tracked) return error.InvalidArguments;
                if (tracked or all.bool) for (state.working_tree_changes) |file| try paths.append(a, file.path);
                if (!tracked and all.bool) for (state.untracked_changes) |file| try paths.append(a, file.path);
            }
            break :blk .{ .operation = operations.commit, .request = .{ .commit = .{
                .files = paths.items,
                .message = opts.message orelse return error.InvalidArguments,
                .options = .{ .amend = opts.amend, .sign_off = opts.signoff, .allow_empty = opts.empty, .sign_commit = opts.signCommit, .no_verify = opts.noVerify, .verbose = opts.verbose, .require_user_config = opts.requireUserConfig, .use_editor = opts.useEditor },
            } } };
        },
    };
}
