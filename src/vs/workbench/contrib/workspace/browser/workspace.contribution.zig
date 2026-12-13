// Port of WorkspaceTrustRequestHandler in
// src/vs/workbench/contrib/workspace/browser/workspace.contribution.ts.
// Terminal dialogs show the canonical local folder and plain text details.
const std = @import("std");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");

pub const WorkspaceTrustRequestHandler = struct {
    dialog: dialogs.IDialogService,

    pub fn prompt(self: @This(), allocator: std.mem.Allocator, path: []const u8, message: ?[]const u8, handler: dialogs.PromptHandler) !dialogs.IDialogHandle {
        const detail = try std.fmt.allocPrint(allocator, "{s}\n{s}\nOnly continue if you trust the authors of these files.", .{ path, message orelse "You are trying to open an untrusted folder." });
        return self.dialog.prompt(.{
            .message = "Do you trust the authors of the files in this folder?",
            .detail = detail,
            .buttons = &.{ "Trust Folder & Continue", "Cancel" },
            .severity = .Info,
        }, handler);
    }
};
