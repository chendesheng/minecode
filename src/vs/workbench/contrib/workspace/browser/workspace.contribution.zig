// Port of WorkspaceTrustRequestHandler in
// src/vs/workbench/contrib/workspace/browser/workspace.contribution.ts.
// Terminal dialogs show the canonical local folder and plain text details.
const std = @import("std");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");

const api = @import("../../../../platform/workspace/common/workspaceTrust.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
pub const WorkspaceTrustRequestHandler = struct {
    pub const ID = "workbench.contrib.workspaceTrustRequestHandler";
    allocator: std.mem.Allocator,
    dialog: dialogs.IDialogService,
    listener: @import("../../../../base/common/event.zig").SignalSubscription,

    pub fn createContribution(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, allocator: *std.mem.Allocator) !IDisposable {
        const service = try accessor.get(api.workspace_trust_request_service_id);
        const self = try allocator.create(WorkspaceTrustRequestHandler);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator.*, .dialog = (try accessor.get(dialogs.dialog_service_id)).*, .listener = try service.on_did_initiate_resources_trust_request.listenDisposable(self, onRequest) };
        return .from(WorkspaceTrustRequestHandler, self, destroy);
    }

    fn destroy(self: *WorkspaceTrustRequestHandler) void {
        self.listener.dispose();
        self.allocator.destroy(self);
    }

    fn onRequest(options: *api.ResourceTrustRequestOptions, self: *WorkspaceTrustRequestHandler) !void {
        options.handle = try self.prompt(options.allocator, options.path, options.message, options.handler);
    }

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
