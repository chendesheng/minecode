// Port of the local resource request contract in src/vs/platform/workspace/common/workspaceTrust.ts.
// The caller checks for existing trust before requesting a prompt. Native
// callbacks and a cancellation handle replace the shared resource promise.
const std = @import("std");
const dialogs = @import("../../dialogs/common/dialogs.zig");
const Emitter = @import("../../../base/common/event.zig").Emitter;
pub const workspace_trust_management_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(IWorkspaceTrustManagementService, "workspaceTrustManagementService");

/// Selected terminal roots have fixed trust for the lifetime of the window.
/// Owners with mutable trust publish changes after updating the value.
pub const IWorkspaceTrustManagementService = struct {
    context: *anyopaque,
    is_workspace_trusted: *const fn (*anyopaque) bool,
    on_did_change_trust: ?*Emitter(bool) = null,

    pub fn isWorkspaceTrusted(self: @This()) bool {
        return self.is_workspace_trusted(self.context);
    }
};

pub const workspace_trust_request_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(IWorkspaceTrustRequestService, "workspaceTrustRequestService");

pub const ResourceTrustRequestOptions = struct {
    allocator: std.mem.Allocator,
    path: []const u8,
    message: ?[]const u8,
    handler: dialogs.PromptHandler,
    handle: ?dialogs.IDialogHandle = null,
};
pub const IWorkspaceTrustRequestService = struct {
    context: *anyopaque,
    on_did_initiate_resources_trust_request: *Emitter(*ResourceTrustRequestOptions),
    request: *const fn (*anyopaque, []const u8, ?[]const u8, dialogs.PromptHandler) anyerror!dialogs.IDialogHandle,

    pub fn requestResourcesTrust(self: IWorkspaceTrustRequestService, path: []const u8, message: ?[]const u8, handler: dialogs.PromptHandler) !dialogs.IDialogHandle {
        return self.request(self.context, path, message, handler);
    }
};
