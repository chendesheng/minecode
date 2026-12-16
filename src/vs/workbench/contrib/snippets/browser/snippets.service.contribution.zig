// Port of `src/vs/workbench/contrib/snippets/browser/snippets.service.contribution.ts`.
// The extension point belongs to the window registry and accepts manifests
// before a consumer first resolves the delayed service.
const std = @import("std");
const Allocator = std.mem.Allocator;
const services = @import("../../../../platform/instantiation/common/extensions.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const loader = @import("../../../../platform/extensionResourceLoader/common/extensionResourceLoader.zig");
const registry = @import("../../../services/extensions/common/extensionsRegistry.zig");
const lifecycle = @import("../../../services/lifecycle/common/lifecycle.zig");
const snippets = @import("snippets.zig");
const SnippetsService = @import("snippetsService.zig").SnippetsService;

pub fn registerExtensionPoint(points: *registry.ExtensionsRegistry) !void {
    _ = try points.registerExtensionPoint("snippets");
}

pub fn registerSingleton(singletons: *services.SingletonRegistry) !void {
    try services.registerSingleton(singletons, snippets.snippets_service_id, .{
        .create = createService,
        .dispose = disposeService,
        .supports_delayed_instantiation = true,
    });
}

fn createService(allocator: Allocator, accessor: Accessor) !*snippets.ISnippetsService {
    const points = try accessor.get(registry.extensions_registry_id);
    const phases = try accessor.get(lifecycle.lifecycle_service_id);
    const resources = try accessor.get(loader.extension_resource_loader_service_id);
    const instance = try allocator.create(SnippetsService);
    errdefer allocator.destroy(instance);
    instance.* = .init(allocator, resources.*);
    errdefer instance.deinit();
    instance.api = instance.interface();
    try instance.start(points, phases.*);
    return &instance.api;
}

fn disposeService(allocator: Allocator, api: *snippets.ISnippetsService) void {
    const instance: *SnippetsService = @fieldParentPtr("api", api);
    instance.deinit();
    allocator.destroy(instance);
}
