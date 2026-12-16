// Port of vscode/extensions/git/src/actionButton.ts. The native publisher
// still requires a configured remote. Persisted post-commit choices and
// branch-protection prompts remain unported.
const std = @import("std");
const git = @import("../../../vs/workbench/contrib/git/common/gitService.zig");
const scm = @import("../../../vs/workbench/contrib/scm/common/scm.zig");
const ConfigurationService = @import("../../../vs/workbench/services/configuration/browser/configurationService.zig").ConfigurationService;
const observable = @import("../../../vs/base/common/observableInternal/observables/observableValue.zig");
const debug = @import("../../../vs/base/common/observableInternal/debugName.zig");

pub const ActionButton = struct {
    value: *observable.ObservableValue(?*const scm.ActionButton, void),
    // The previous command remains valid through synchronous event delivery.
    slots: [2]Slot = undefined,
    settings: Settings = .{},

    const Slot = struct { descriptor: scm.ActionButton, title: [128]u8 };
    const Settings = struct {
        commit: bool = true,
        publish: bool = true,
        sync: bool = true,
        enable_smart: bool = false,
        suggest_smart: bool = true,
        tracked_only: bool = false,

        fn read(config: *ConfigurationService, root: []const u8, key: []const u8, fallback: bool) bool {
            const v = config.getValue(key, .{ .resource = root }) orelse return fallback;
            return if (v.* == .bool) v.bool else fallback;
        }
    };

    pub fn init(allocator: std.mem.Allocator) !ActionButton {
        return .{ .value = try observable.ObservableValue(?*const scm.ActionButton, void).init(allocator, debug.DebugNameData.init(null, "Git.provider.actionButton", null), null, equals, null) };
    }

    fn equals(a: ?*const scm.ActionButton, b: ?*const scm.ActionButton) bool {
        const left = a orelse return b == null;
        const right = b orelse return false;
        return left.enabled == right.enabled and left.secondary.len == right.secondary.len and
            std.mem.eql(u8, left.command.id, right.command.id) and std.mem.eql(u8, left.command.title, right.command.title);
    }

    pub fn configure(self: *ActionButton, config: ?*ConfigurationService, root: []const u8) void {
        self.settings = .{};
        const service = config orelse return;
        const mode = service.getValue("git.smartCommitChanges", .{ .resource = root });
        self.settings = .{
            .commit = Settings.read(service, root, "git.showActionButton.commit", true),
            .publish = Settings.read(service, root, "git.showActionButton.publish", true),
            .sync = Settings.read(service, root, "git.showActionButton.sync", true),
            .enable_smart = Settings.read(service, root, "git.enableSmartCommit", false),
            .suggest_smart = Settings.read(service, root, "git.suggestSmartCommit", true),
            .tracked_only = if (mode) |v| v.* == .string and std.mem.eql(u8, v.string, "tracked") else false,
        };
    }

    pub const State = struct {
        repository: *const git.GitRepositoryState,
        mixed: bool = true,
        committing: bool = false,
        checking_out: bool = false,
        syncing: bool = false,
    };

    pub fn update(self: *ActionButton, state: State) void {
        const slot = if (self.value.get() == &self.slots[0].descriptor) &self.slots[1] else &self.slots[0];
        slot.descriptor = self.button(state, &slot.title) orelse return self.value.set(null, null, null);
        self.value.set(&slot.descriptor, null, null);
    }

    fn repositoryHasChangesToCommit(self: *const ActionButton, state: State) bool {
        const repository = state.repository;
        if (repository.index_changes.len != 0) return true;
        const settings = self.settings;
        if (!settings.enable_smart and !settings.suggest_smart) return false;
        if (repository.working_tree_changes.len != 0) return true;
        return state.mixed and repository.untracked_changes.len != 0 and !(settings.enable_smart and settings.tracked_only);
    }

    fn button(self: *const ActionButton, state: State, title: []u8) ?scm.ActionButton {
        const repo = state.repository;
        const head = repo.head orelse return null;
        const changes = self.repositoryHasChangesToCommit(state);
        const continuing = repo.merge_in_progress or repo.rebase_in_progress;
        const branch = head.ref.ref_type != .tag and head.ref.name != null;
        const commit: ?scm.ActionButton = if (!self.settings.commit) null else .{
            .command = .{ .id = "git.commit", .title = if (continuing) "$(check) Continue" else "$(check) Commit" },
            .enabled = !state.committing and (changes or (continuing and repo.merge_changes.len == 0)),
            .secondary = if (!continuing and branch) @import("postCommitCommands.zig").getSecondaryCommands() else &.{},
        };
        if ((changes and commit != null) or continuing or state.committing) return commit;
        const enabled = !state.checking_out and !state.syncing;
        if (head.upstream == null) {
            if (!self.settings.publish or !branch or repo.remotes.len == 0) return commit;
            return .{ .command = .{ .id = "git.publish", .title = if (state.syncing) "$(sync~spin) Publish Branch" else "$(cloud-upload) Publish Branch" }, .enabled = enabled, .secondary = &.{} };
        }
        const ahead = head.ahead orelse 0;
        const behind = head.behind orelse 0;
        if (!self.settings.sync or (ahead == 0 and behind == 0)) return commit;
        var writer = std.Io.Writer.fixed(title);
        writer.writeAll(if (state.syncing) "$(sync~spin) Sync Changes" else "$(sync) Sync Changes") catch unreachable;
        if (behind > 0) writer.print(" {d}$(arrow-down)", .{behind}) catch unreachable;
        if (ahead > 0) writer.print(" {d}$(arrow-up)", .{ahead}) catch unreachable;
        return .{ .command = .{ .id = "git.sync", .title = writer.buffered() }, .enabled = enabled, .secondary = &.{} };
    }
};

test "Git action button follows smart commit, operation and branch state" {
    var action = try ActionButton.init(std.testing.allocator);
    defer action.value.destroy();
    var repo = git.GitRepositoryState{};
    const state = ActionButton.State{ .repository = &repo };
    action.update(state);
    try std.testing.expect(action.value.get() == null);
    repo.head = .{ .ref = .{ .ref_type = .head, .name = "main" }, .upstream = .{ .remote = "origin", .name = "main" }, .behind = 2 };
    action.update(state);
    try std.testing.expectEqualStrings("$(sync) Sync Changes 2$(arrow-down)", action.value.get().?.command.title);
    action.update(.{ .repository = &repo, .syncing = true });
    try std.testing.expect(!action.value.get().?.enabled);
    var files = [_]git.GitChange{.{ .path = "new", .status = '?' }};
    repo.untracked_changes = &files;
    action.update(state);
    try std.testing.expectEqualStrings("git.commit", action.value.get().?.command.id);
    try std.testing.expect(action.value.get().?.enabled);
    action.settings.enable_smart = true;
    action.settings.tracked_only = true;
    action.update(state);
    try std.testing.expectEqualStrings("git.sync", action.value.get().?.command.id);
    repo.index_changes = &files;
    action.update(.{ .repository = &repo, .committing = true });
    try std.testing.expectEqualStrings("git.commit", action.value.get().?.command.id);
    try std.testing.expect(!action.value.get().?.enabled);
    repo.index_changes = &.{};
    repo.rebase_in_progress = true;
    repo.merge_changes = &files;
    action.update(state);
    try std.testing.expectEqualStrings("$(check) Continue", action.value.get().?.command.title);
    try std.testing.expect(!action.value.get().?.enabled);
    try std.testing.expectEqual(0, action.value.get().?.secondary.len);
    repo.merge_changes = &.{};
    action.update(state);
    try std.testing.expect(action.value.get().?.enabled);
}
