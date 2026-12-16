// Port of the Git-provided secondary command groups in
// vscode/extensions/git/src/postCommitCommands.ts. The native extension uses
// the provider context for SourceControl and stores only the remaining
// post-commit command id in the command argument.
// Branch-protection prompts, third-party providers and persisted default
// command preferences remain unported.
const Descriptor = @import("../../../vs/workbench/contrib/scm/common/scm.zig").Command;

const commit_commands = [_]Descriptor{
    .{ .id = "git.commit", .title = "Commit" },
    .{ .id = "git.commitAmend", .title = "Commit (Amend)" },
};
const post_commit_commands = [_]Descriptor{
    .{ .id = "git.commit", .title = "Commit & Push", .arguments = .{ .string = "git.push" } },
    .{ .id = "git.commit", .title = "Commit & Sync", .arguments = .{ .string = "git.sync" } },
};
const secondary_commands = [_][]const Descriptor{ &commit_commands, &post_commit_commands };

pub fn getSecondaryCommands() []const []const Descriptor {
    return &secondary_commands;
}
