// Terminal projection of vscode/extensions/git/src/actionButton.ts.
// The Git provider supplies action-button command groups; SCM renders them.
// Branch protection and post-commit preference state
// remain to be ported from the upstream ActionButton and CommitCommandsCenter.
const GitRepositoryState = @import("../../../vs/workbench/contrib/git/common/gitService.zig").GitRepositoryState;
const BranchAction = @import("../../../vs/workbench/contrib/scm/common/scm.zig").BranchAction;

pub fn branchAction(state: *const GitRepositoryState) ?BranchAction {
    if (state.merge_in_progress or state.rebase_in_progress) return null;
    const head = state.head orelse return null;
    const ahead = head.ahead orelse 0;
    const behind = head.behind orelse 0;
    if (head.upstream != null and (ahead > 0 or behind > 0)) return .{ .sync = .{ .ahead = ahead, .behind = behind } };
    if (head.ref.name != null and head.upstream == null and state.remotes.len != 0) return .publish;
    return null;
}

/// The terminal renders a check icon beside the primary command title.
pub fn getCommitActionButton(state: *const GitRepositoryState, running: bool) @import("../../../vs/workbench/contrib/scm/common/scm.zig").CommitButton {
    const continuing = state.merge_in_progress or state.rebase_in_progress;
    return .{
        .title = if (continuing) "Continue" else "Commit",
        .enabled = !running and state.merge_changes.len == 0 and (continuing or state.index_changes.len != 0 or state.working_tree_changes.len != 0 or state.untracked_changes.len != 0),
    };
}

pub fn getCommitActionButtonSecondaryCommands(state: *const GitRepositoryState) []const []const @import("../../../vs/workbench/contrib/scm/common/scm.zig").CommitActionDescriptor {
    if (state.merge_in_progress or state.rebase_in_progress) return &.{};
    const head = state.head orelse return &.{};
    if (head.ref.ref_type == .tag or head.ref.name == null) return &.{};
    return @import("postCommitCommands.zig").getSecondaryCommands();
}
