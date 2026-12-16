// Port of `src/vs/platform/extensionResourceLoader/common/extensionResourceLoaderService.ts`.
// The local resource path delegates to IFileService. The desktop port
// currently has no gallery resource endpoint or request headers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const files = @import("../../files/common/files.zig");
const services = @import("../../instantiation/common/extensions.zig");
const Accessor = @import("../../instantiation/common/instantiation.zig").ServicesAccessor;
const loader = @import("extensionResourceLoader.zig");
const API = loader.IExtensionResourceLoaderService;

pub fn registerSingleton(registry: *services.SingletonRegistry) !void {
    try services.registerSingleton(registry, loader.extension_resource_loader_service_id, .{
        .create = createService,
        .dispose = disposeService,
        .supports_delayed_instantiation = true,
    });
}

fn createService(allocator: Allocator, accessor: Accessor) !*API {
    const file_service = try accessor.get(files.file_service_id);
    const self = try allocator.create(ExtensionResourceLoaderService);
    self.* = .{ .file_service = file_service.* };
    self.api = self.interface();
    return &self.api;
}

fn disposeService(allocator: Allocator, api: *API) void {
    const self: *ExtensionResourceLoaderService = @fieldParentPtr("api", api);
    allocator.destroy(self);
}

pub const ExtensionResourceLoaderService = struct {
    file_service: files.IFileService,
    api: API = undefined,

    pub fn interface(self: *ExtensionResourceLoaderService) API {
        return .{ .context = self, .read = readExtensionResource };
    }

    fn readExtensionResource(context: *anyopaque, allocator: Allocator, resource: std.Uri) ![]u8 {
        const self: *ExtensionResourceLoaderService = @ptrCast(@alignCast(context));
        return self.file_service.readFile(allocator, resource);
    }
};
