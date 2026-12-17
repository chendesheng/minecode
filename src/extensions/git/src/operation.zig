// Port of the state-tracking half of `vscode/extensions/git/src/operation.ts`.
//
// Upstream command handlers are asynchronous JavaScript, so the OperationManager
// only tracks which kinds are in flight. The terminal Git CLI is blocking, so
// `Repository` runs the actual request on a backing WorkerIo worker and queues
// further requests behind it; this file keeps upstream's kind metadata and the
// isIdle/shouldDisableCommands/shouldShowProgress queries.
const std = @import("std");

pub const Kind = enum {
    add,
    apply,
    blame,
    branch,
    check_ignore,
    checkout,
    checkout_tracking,
    cherry_pick,
    clean,
    commit,
    config,
    delete_branch,
    delete_ref,
    delete_remote_ref,
    delete_tag,
    delete_worktree,
    diff,
    fetch,
    find_tracking_branches,
    get_branch,
    get_branches,
    get_commit_template,
    get_object_details,
    get_object_files,
    get_refs,
    get_remote_refs,
    hash_object,
    ignore,
    log,
    log_file,
    merge,
    merge_abort,
    merge_base,
    move,
    post_commit_command,
    pull,
    push,
    remote,
    rename_branch,
    remove,
    reset,
    rebase,
    rebase_abort,
    rebase_continue,
    refresh,
    restore,
    revert_files,
    rev_list,
    rev_parse,
    set_branch_upstream,
    show,
    stage,
    status,
    stash,
    submodule_update,
    sync,
    tag,
    worktree,
};

/// Upstream `BaseOperation` flags. `ref_label` is the checkout ref label used
/// by the status bar while a checkout is running.
pub const Operation = struct {
    kind: Kind,
    blocking: bool = false,
    read_only: bool = false,
    remote: bool = false,
    retry: bool = false,
    show_progress: bool = false,
    ref_label: ?[]const u8 = null,
};

/// OperationResult is borrowed during synchronous event delivery.
pub const OperationResult = struct {
    operation: Operation,
    failure: ?anyerror = null,
};

pub fn checkout(ref_label: ?[]const u8) Operation {
    return .{ .kind = .checkout, .blocking = true, .show_progress = true, .ref_label = ref_label };
}

pub fn checkoutTracking(ref_label: ?[]const u8) Operation {
    return .{ .kind = .checkout_tracking, .blocking = true, .show_progress = true, .ref_label = ref_label };
}

pub const refresh: Operation = .{ .kind = .refresh, .show_progress = true };
pub const merge: Operation = .{ .kind = .merge, .blocking = true, .show_progress = true };
pub const merge_abort: Operation = .{ .kind = .merge_abort, .blocking = true, .show_progress = true };
pub const rebase: Operation = .{ .kind = .rebase, .blocking = true, .show_progress = true };
pub const rebase_abort: Operation = .{ .kind = .rebase_abort, .blocking = true, .show_progress = true };
pub const rebase_continue: Operation = .{ .kind = .rebase_continue, .blocking = true, .show_progress = true };
pub const branch: Operation = .{ .kind = .branch, .show_progress = true };
pub const commit: Operation = .{ .kind = .commit, .blocking = true, .show_progress = true };
pub const fetch: Operation = .{ .kind = .fetch, .remote = true, .retry = true, .show_progress = true };
pub const pull: Operation = .{ .kind = .pull, .blocking = true, .remote = true, .retry = true, .show_progress = true };
pub const push: Operation = .{ .kind = .push, .blocking = true, .remote = true, .show_progress = true };
pub const publish: Operation = .{ .kind = .push, .blocking = true, .remote = true, .show_progress = true };
pub const sync: Operation = .{ .kind = .sync, .blocking = true, .remote = true, .retry = true, .show_progress = true };
pub const stash: Operation = .{ .kind = .stash, .show_progress = true };
pub const clean: Operation = .{ .kind = .clean, .show_progress = true };
pub const remote: Operation = .{ .kind = .remote, .show_progress = true };

/// Port of `OperationManager`.
pub const OperationManager = struct {
    allocator: std.mem.Allocator,
    active: std.AutoHashMap(Kind, KindState),

    pub const KindState = struct {
        count: usize = 0,
        blocking: bool = false,
        read_only: bool = false,
        show_progress: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator) OperationManager {
        return .{ .allocator = allocator, .active = std.AutoHashMap(Kind, KindState).init(allocator) };
    }

    pub fn deinit(self: *OperationManager) void {
        self.active.deinit();
    }

    pub fn start(self: *OperationManager, operation: Operation) !void {
        const entry = try self.active.getOrPut(operation.kind);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        entry.value_ptr.count += 1;
        entry.value_ptr.blocking = entry.value_ptr.blocking or operation.blocking;
        entry.value_ptr.read_only = entry.value_ptr.read_only or operation.read_only;
        entry.value_ptr.show_progress = entry.value_ptr.show_progress or operation.show_progress;
    }

    pub fn end(self: *OperationManager, operation: Operation) void {
        const entry = self.active.getEntry(operation.kind) orelse return;
        if (entry.value_ptr.count <= 1) {
            _ = self.active.remove(operation.kind);
        } else {
            entry.value_ptr.count -= 1;
        }
    }

    pub fn getOperations(self: *const OperationManager, kind: Kind) usize {
        return if (self.active.get(kind)) |state| state.count else 0;
    }

    pub fn isIdle(self: *const OperationManager) bool {
        var values = self.active.valueIterator();
        while (values.next()) |state| {
            if (!state.read_only) return false;
        }
        return true;
    }

    pub fn isRunning(self: *const OperationManager, kind: Kind) bool {
        return self.active.contains(kind);
    }

    pub fn shouldDisableCommands(self: *const OperationManager) bool {
        var values = self.active.valueIterator();
        while (values.next()) |state| {
            if (state.blocking) return true;
        }
        return false;
    }

    pub fn shouldShowProgress(self: *const OperationManager) bool {
        var values = self.active.valueIterator();
        while (values.next()) |state| {
            if (state.show_progress) return true;
        }
        return false;
    }
};

test "operation: manager tracks kinds" {
    var manager = OperationManager.init(std.testing.allocator);
    defer manager.deinit();
    try std.testing.expect(!manager.isRunning(.checkout));
    try manager.start(checkout("main"));
    try std.testing.expect(manager.isRunning(.checkout));
    try std.testing.expectEqual(@as(usize, 1), manager.getOperations(.checkout));
    try std.testing.expect(manager.shouldDisableCommands());
    try manager.start(commit);
    try std.testing.expect(manager.isRunning(.commit));
    try std.testing.expect(!manager.isIdle());
    manager.end(checkout("main"));
    try std.testing.expect(!manager.isRunning(.checkout));
    try std.testing.expect(manager.isRunning(.commit));
    manager.end(commit);
    try std.testing.expect(!manager.isRunning(.commit));
    try std.testing.expect(manager.isIdle());
    try std.testing.expect(!manager.shouldDisableCommands());
}
