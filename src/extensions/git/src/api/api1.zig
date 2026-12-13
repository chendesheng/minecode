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
