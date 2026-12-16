// Port of `src/vs/platform/extensionResourceLoader/common/extensionResourceLoader.ts`.
// Installed extension resources only. Gallery requests remain unported.
const std = @import("std");
const instantiation = @import("../../instantiation/common/instantiation.zig");

pub const extension_resource_loader_service_id = instantiation.ServiceIdentifier(IExtensionResourceLoaderService, "extensionResourceLoaderService");

pub const IExtensionResourceLoaderService = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, std.mem.Allocator, std.Uri) anyerror![]u8,

    /// The caller owns the returned bytes.
    pub fn readExtensionResource(self: IExtensionResourceLoaderService, allocator: std.mem.Allocator, resource: std.Uri) ![]u8 {
        return self.read(self.context, allocator, resource);
    }
};
