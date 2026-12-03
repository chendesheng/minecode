// Port of `vscode/extensions/git/src/statusbar.ts`.
//
// The browser status bars subscribe to repository events and recompute their
// `Command` getters on demand. The terminal port keeps the same split
// (`CheckoutStatusBar`, `SyncStatusBar`, `StatusBarCommands`) but receives a
// borrowed repository snapshot from `repository.zig`; strings are allocated in
// the repository-owned status-bar arena.
//
// Terminal adaptations and remaining gaps:
// - Status-bar titles emit upstream `$(codicon)` markers (`$(git-branch)`,
//   `$(sync)`, `$(cloud-upload)`, `$(lock)`, `$(loading~spin)`, `$(sync~spin)`),
//   which `StatusbarItem` resolves through `IIconPresenter` to Nerd Font
//   Codicon glyphs or plain-mode fallbacks. The `glyph_*` constants remain as
//   plain glyphs for the checkout quick picker until quick-input labels render
//   codicon markup.
// - Operation progress states use upstream's disabled command and tooltip;
//   `RepositoryState` carries the `Repository.operations` checkout/commit/sync
//   running flags and the running checkout's `refLabel`.
// - Branch protection uses the snapshot flag; the branch-protection provider
//   registry is not ported, so the flag is currently always false.
// - Remote source publishers are not available in the terminal Git model, so
//   the "publish to provider" variant when a repository has no remotes is not
//   produced.
const std = @import("std");
const Allocator = std.mem.Allocator;
const git_common = @import("../../../vs/workbench/contrib/git/common/gitService.zig");
const GitBranch = git_common.GitBranch;
const GitRemote = git_common.GitRemote;
const Command = @import("../../../vs/editor/common/languages.zig").Command;

/// Terminal glyphs replacing the upstream checkout/sync codicons.
pub const glyph_branch = "\u{2387}";
pub const glyph_branch_conflicts = "\u{2387}!";
pub const glyph_branch_staged = "\u{2387}+";
pub const glyph_branch_changes = "\u{2387}*";
pub const glyph_tag = "\u{2302}";
pub const glyph_remote = "\u{2601}";
pub const glyph_commit = "\u{25CF}";
pub const glyph_sync = "\u{21BB}";
pub const glyph_publish = "\u{21E7}";
pub const glyph_lock = "\u{26BF}";
pub const glyph_loading = "\u{25CC}";

pub const checkout_command_id = "git.checkout";
pub const sync_command_id = "git.sync";
pub const publish_command_id = "git.publish";

/// Borrowed repository state consumed by the two status bars.
pub const RepositoryState = struct {
    head: ?GitBranch = null,
    remotes: []const GitRemote = &.{},
    index_changes: usize = 0,
    working_tree_changes: usize = 0,
    untracked_changes: usize = 0,
    merge_in_progress: bool = false,
    rebase_in_progress: bool = false,
    is_hidden: bool = false,
    /// Ported from `Repository.isBranchProtected()` using the
    /// `git.branchProtection` settings provider; providers contributed through
    /// the Git extension API are not bridged into the native workbench.
    is_branch_protected: bool = false,
    /// Running states from `Repository.operations` (operation.ts).
    is_checkout_running: bool = false,
    is_commit_running: bool = false,
    is_sync_running: bool = false,
    /// `CheckoutOperation.refLabel`, set while a checkout is running.
    ref_label: ?[]const u8 = null,

    /// Upstream `Repository.headLabel`.
    pub fn headLabel(self: RepositoryState, allocator: Allocator) ![]const u8 {
        const head = self.head orelse return allocator.dupe(u8, "");
        const name = if (head.ref.name) |value|
            value
        else if (head.ref.commit) |commit|
            commit[0..@min(commit.len, 8)]
        else
            "";
        const working = self.working_tree_changes + self.untracked_changes;
        return std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{
            name,
            if (working > 0) "*" else "",
            if (self.index_changes > 0) "+" else "",
            if (self.merge_in_progress or self.rebase_in_progress) "!" else "",
        });
    }

    /// Upstream `Repository.syncLabel`.
    pub fn syncLabel(self: RepositoryState, allocator: Allocator) ![]const u8 {
        const head = self.head orelse return allocator.dupe(u8, "");
        const upstream = head.upstream orelse return allocator.dupe(u8, "");
        if (head.ref.name == null or head.ref.commit == null) return allocator.dupe(u8, "");
        const ahead = head.ahead orelse 0;
        const behind = head.behind orelse 0;
        if (ahead == 0 and behind == 0) return allocator.dupe(u8, "");
        if (self.findRemote(upstream.remote)) |remote| {
            if (remote.is_read_only) return std.fmt.allocPrint(allocator, "{d}\u{2193}", .{behind});
        }
        return std.fmt.allocPrint(allocator, "{d}\u{2193} {d}\u{2191}", .{ behind, ahead });
    }

    /// Upstream `Repository.syncTooltip`.
    pub fn syncTooltip(self: RepositoryState, allocator: Allocator) ![]const u8 {
        const head = self.head orelse return allocator.dupe(u8, "Synchronize Changes");
        const upstream = head.upstream orelse return allocator.dupe(u8, "Synchronize Changes");
        if (head.ref.name == null or head.ref.commit == null) return allocator.dupe(u8, "Synchronize Changes");
        const ahead = head.ahead orelse 0;
        const behind = head.behind orelse 0;
        if (ahead == 0 and behind == 0) return allocator.dupe(u8, "Synchronize Changes");
        const read_only = if (self.findRemote(upstream.remote)) |remote| remote.is_read_only else false;
        if (read_only or ahead == 0) {
            return std.fmt.allocPrint(allocator, "Pull {d} commits from {s}/{s}", .{ behind, upstream.remote, upstream.name });
        }
        if (behind == 0) {
            return std.fmt.allocPrint(allocator, "Push {d} commits to {s}/{s}", .{ ahead, upstream.remote, upstream.name });
        }
        return std.fmt.allocPrint(allocator, "Pull {d} and push {d} commits between {s}/{s}", .{ behind, ahead, upstream.remote, upstream.name });
    }

    fn findRemote(self: RepositoryState, name: []const u8) ?GitRemote {
        for (self.remotes) |remote| {
            if (std.mem.eql(u8, remote.name, name)) return remote;
        }
        return null;
    }
};

pub const CheckoutStatusBar = struct {
    pub fn command(_: *const CheckoutStatusBar, repository: RepositoryState, allocator: Allocator) !Command {
        const tooltip_text: []const u8 = if (repository.is_checkout_running)
            "Checking Out Branch/Tag..."
        else if (repository.is_commit_running)
            "Committing Changes..."
        else if (repository.is_sync_running)
            "Synchronizing Changes..."
        else
            "Checkout Branch/Tag...";
        const label = if (repository.ref_label) |value|
            try allocator.dupe(u8, value)
        else blk: {
            var head_label = try repository.headLabel(allocator);
            if (repository.rebase_in_progress) {
                head_label = try std.fmt.allocPrint(allocator, "{s} (Rebasing)", .{head_label});
            }
            break :blk head_label;
        };
        const icon = if (repository.is_checkout_running) "$(loading~spin)" else checkoutIcon(repository);
        const running = repository.is_checkout_running or repository.is_commit_running or repository.is_sync_running;
        return .{
            .id = if (running) "" else checkout_command_id,
            .title = try std.fmt.allocPrint(allocator, "{s} {s}", .{ icon, label }),
            .tooltip = try std.fmt.allocPrint(allocator, "{s}, {s}", .{ label, tooltip_text }),
        };
    }

    fn checkoutIcon(repository: RepositoryState) []const u8 {
        const head = repository.head orelse return "";
        if (head.ref.ref_type == .head and head.ref.name != null) {
            if (repository.is_branch_protected) return "$(lock)";
            if (repository.merge_in_progress or repository.rebase_in_progress) return "$(git-branch-conflicts)";
            if (repository.index_changes > 0) return "$(git-branch-staged-changes)";
            if (repository.working_tree_changes + repository.untracked_changes > 0) return "$(git-branch-changes)";
            return "$(git-branch)";
        }
        if (head.ref.ref_type == .tag) return "$(tag)";
        return "$(git-commit)";
    }
};

pub const SyncStatusBar = struct {
    /// Upstream `SyncStatusBarState.enabled`; toggled by
    /// `git.enableStatusBarSync`.
    enabled: bool = true,

    pub fn setEnabled(self: *SyncStatusBar, enabled: bool) void {
        self.enabled = enabled;
    }

    pub fn command(self: *const SyncStatusBar, repository: RepositoryState, allocator: Allocator) !?Command {
        if (!self.enabled) return null;
        if (repository.remotes.len == 0) {
            // Upstream falls back to the remote source publisher registry here;
            // the terminal Git model has no publisher registry.
            return null;
        }

        const head = repository.head;
        var icon: []const u8 = "$(sync)";
        var text: []const u8 = "";
        var command_id: []const u8 = "";
        var tooltip: []const u8 = "";

        if (head != null and head.?.ref.name != null and head.?.ref.commit != null) {
            if (head.?.upstream != null) {
                const ahead = head.?.ahead orelse 0;
                const behind = head.?.behind orelse 0;
                if (ahead > 0 or behind > 0) text = try repository.syncLabel(allocator);
                command_id = sync_command_id;
                tooltip = try repository.syncTooltip(allocator);
            } else {
                icon = "$(cloud-upload)";
                command_id = publish_command_id;
                tooltip = "Publish Branch";
            }
        }

        if (repository.is_checkout_running) {
            command_id = "";
            tooltip = "Checking Out Changes...";
        }
        if (repository.is_commit_running) {
            command_id = "";
            tooltip = "Committing Changes...";
        }
        if (repository.is_sync_running) {
            icon = "$(sync~spin)";
            command_id = "";
            tooltip = "Synchronizing Changes...";
        }
        const title = std.mem.trim(u8, try std.fmt.allocPrint(allocator, "{s} {s}", .{ icon, text }), " ");
        return .{
            .id = command_id,
            .title = title,
            .tooltip = if (tooltip.len == 0) null else tooltip,
        };
    }
};

/// Upstream `StatusBarCommands`.
pub const StatusBarCommands = struct {
    checkout: CheckoutStatusBar = .{},
    sync: SyncStatusBar = .{},

    pub fn setEnabled(self: *StatusBarCommands, enabled: bool) void {
        self.sync.setEnabled(enabled);
    }

    /// Returns the upstream ordered command list. The returned strings and
    /// slice are owned by `allocator`.
    pub fn commands(self: *const StatusBarCommands, repository: RepositoryState, allocator: Allocator) ![]Command {
        if (repository.is_hidden) return &.{};
        const checkout = try self.checkout.command(repository, allocator);
        const sync = try self.sync.command(repository, allocator);
        const length: usize = 1 + @as(usize, @intFromBool(sync != null));
        const result = try allocator.alloc(Command, length);
        result[0] = checkout;
        if (sync) |command_value| result[1] = command_value;
        return result;
    }
};

test "statusbar: checkout title, tooltip and icons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bar = StatusBarCommands{};

    const branch = GitBranch{ .ref = .{ .ref_type = .head, .name = "main", .commit = "0123456789abcdef" } };
    var repo = RepositoryState{ .head = branch };
    var commands = try bar.commands(repo, allocator);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqualStrings("git.checkout", commands[0].id);
    try std.testing.expectEqualStrings("$(git-branch) main", commands[0].title);
    try std.testing.expectEqualStrings("main, Checkout Branch/Tag...", commands[0].tooltip.?);

    repo.working_tree_changes = 1;
    repo.index_changes = 2;
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("$(git-branch-staged-changes) main*+", commands[0].title);

    repo.merge_in_progress = true;
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("$(git-branch-conflicts) main*+!", commands[0].title);

    repo.rebase_in_progress = true;
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("$(git-branch-conflicts) main*+! (Rebasing)", commands[0].title);

    repo = .{ .head = .{ .ref = .{ .ref_type = .tag, .name = "v1.0.0", .commit = "abcdef" } } };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("$(tag) v1.0.0", commands[0].title);

    repo = .{ .head = .{ .ref = .{ .ref_type = .head, .commit = "abcdef" } } };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("$(git-commit) abcdef", commands[0].title);

    // Running operations disable the command and show the upstream progress
    // tooltip and loading codicon.
    repo = .{ .head = branch, .is_checkout_running = true, .ref_label = "feature" };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("", commands[0].id);
    try std.testing.expectEqualStrings("$(loading~spin) feature", commands[0].title);
    try std.testing.expectEqualStrings("feature, Checking Out Branch/Tag...", commands[0].tooltip.?);

    repo = .{ .head = branch, .is_commit_running = true };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("", commands[0].id);
    try std.testing.expectEqualStrings("main, Committing Changes...", commands[0].tooltip.?);

    repo = .{ .head = branch, .is_sync_running = true };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("", commands[0].id);
    try std.testing.expectEqualStrings("main, Synchronizing Changes...", commands[0].tooltip.?);
}

test "statusbar: sync/publish command matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var bar = StatusBarCommands{};
    const origin = GitRemote{ .name = "origin", .fetch_url = "file:///repo", .push_url = "file:///repo" };
    const readonly = GitRemote{ .name = "origin", .fetch_url = "file:///repo", .push_url = "no_push", .is_read_only = true };
    var head = GitBranch{
        .ref = .{ .ref_type = .head, .name = "main", .commit = "0123456789abcdef" },
        .upstream = .{ .remote = "origin", .name = "main" },
        .ahead = 3,
        .behind = 2,
    };
    var repo = RepositoryState{ .head = head, .remotes = &.{origin} };
    var commands = try bar.commands(repo, allocator);
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    try std.testing.expectEqualStrings("git.sync", commands[1].id);
    try std.testing.expectEqualStrings("$(sync) 2\u{2193} 3\u{2191}", commands[1].title);

    repo.is_sync_running = true;
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("", commands[1].id);
    try std.testing.expect(std.mem.startsWith(u8, commands[1].title, "$(sync~spin)"));
    try std.testing.expectEqualStrings("Synchronizing Changes...", commands[1].tooltip.?);

    repo.is_sync_running = false;
    repo.is_commit_running = true;
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("", commands[1].id);
    try std.testing.expectEqualStrings("Committing Changes...", commands[1].tooltip.?);

    repo.is_commit_running = false;
    repo.is_checkout_running = true;
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("", commands[1].id);
    try std.testing.expectEqualStrings("Checking Out Changes...", commands[1].tooltip.?);
    repo.is_checkout_running = false;
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("Pull 2 and push 3 commits between origin/main", commands[1].tooltip.?);

    head.upstream = null;
    repo = .{ .head = head, .remotes = &.{origin} };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("git.publish", commands[1].id);
    try std.testing.expectEqualStrings("$(cloud-upload)", commands[1].title);
    try std.testing.expectEqualStrings("Publish Branch", commands[1].tooltip.?);

    head.upstream = .{ .remote = "origin", .name = "main" };
    repo = .{ .head = head, .remotes = &.{readonly} };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqualStrings("$(sync) 2\u{2193}", commands[1].title);
    try std.testing.expectEqualStrings("Pull 2 commits from origin/main", commands[1].tooltip.?);

    // No remotes has no sync/publish command in the terminal port.
    repo = .{ .head = head, .remotes = &.{} };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqual(@as(usize, 1), commands.len);

    bar.setEnabled(false);
    repo = .{ .head = head, .remotes = &.{origin} };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqual(@as(usize, 1), commands.len);

    bar.setEnabled(true);
    repo = .{ .head = head, .remotes = &.{origin}, .is_hidden = true };
    commands = try bar.commands(repo, allocator);
    try std.testing.expectEqual(@as(usize, 0), commands.len);
}
