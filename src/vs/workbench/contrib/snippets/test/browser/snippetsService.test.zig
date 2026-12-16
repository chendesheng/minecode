// Port of `src/vs/workbench/contrib/snippets/test/browser/snippetsService.test.ts`.
// Native regression coverage for the delayed singleton and Restored barrier.
const std = @import("std");
const registry = @import("../../../../services/extensions/common/extensionsRegistry.zig");
const lifecycle = @import("../../../../services/lifecycle/common/lifecycle.zig");
const LifecycleService = @import("../../../../services/lifecycle/common/lifecycleService.zig").LifecycleService;
const Instantiation = @import("../../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;
const files = @import("../../../../../platform/files/common/files.zig");
const ProviderFileService = @import("../../../../../platform/files/common/fileService.zig").ProviderFileService;
const Disk = @import("../../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider;
const loader = @import("../../../../../platform/extensionResourceLoader/common/extensionResourceLoader.zig");
const snippets = @import("../../browser/snippets.zig");
const common = @import("../../../../workbench.common.main.zig");
const desktop = @import("../../../../workbench.desktop.main.zig");

test "snippets: consume current extension users before or after Restored and release subscriptions" {
    const a = std.testing.allocator;
    const root = "vscode/extensions/markdown-basics";
    std.Io.Dir.cwd().access(std.testing.io, root, .{}) catch return error.SkipZigTest;
    const value = try std.json.parseFromSlice(std.json.Value, a,
        \\[{"language":"markdown","path":"./snippets/markdown.code-snippets"}]
    , .{});
    defer value.deinit();
    var catalog = try registry.scan(a, std.testing.io, &.{root});
    defer catalog.deinit();
    var empty = try registry.scan(a, std.testing.io, &.{});
    defer empty.deinit();

    const Timing = enum { before, after, cancel };
    for ([_]Timing{ .before, .after, .cancel }) |timing| {
        var points = registry.ExtensionsRegistry.init(a);
        defer points.deinit();
        try common.registerExtensionPoints(&points);
        const point = points.getExtensionPoint("snippets").?;
        try point.acceptUsers(&.{.{
            .description = .{ .identifier = "fixture.markdown", .location = root, .version = "1" },
            .value = value.value,
        }});
        var phases = LifecycleService.init(a);
        defer phases.deinit();
        var lifecycle_api = phases.interface();
        var disk = Disk.init(a, std.testing.io);
        defer disk.deinit();
        var providers = ProviderFileService.init(a);
        defer providers.deinit();
        var file_api = providers.interface();
        const registration = try file_api.registerProvider("file", disk.interface());
        defer registration.dispose();
        var collection = try desktop.createServices(a);
        defer collection.deinit();
        _ = try collection.set(files.file_service_id, &file_api);
        _ = try collection.set(lifecycle.lifecycle_service_id, &lifecycle_api);
        _ = try collection.set(registry.extensions_registry_id, &points);
        var services: Instantiation = undefined;
        try services.init(a, &collection);
        defer services.deinit();
        if (timing == .after) try phases.setPhase(.Restored);
        try std.testing.expect(point.handler == null);
        try std.testing.expect(collection.get(snippets.snippets_service_id).?.value == .descriptor);
        try std.testing.expect(collection.get(loader.extension_resource_loader_service_id).?.value == .descriptor);
        const service = try services.invokeFunction(snippets.getSnippetsService, .{});
        try std.testing.expect(service == try services.invokeFunction(snippets.getSnippetsService, .{}));
        try std.testing.expectEqual(1, points.on_did_change_catalog.listenerCount());
        if (timing != .after) {
            try std.testing.expect(point.handler == null);
            try std.testing.expectEqual(0, (try service.getSnippets("markdown")).len);
            points.setCatalog(&catalog);
            try std.testing.expect((try service.getSnippets("markdown")).len > 0);
            points.setCatalog(&empty);
            try std.testing.expectEqual(0, (try service.getSnippets("markdown")).len);
        }
        if (timing != .cancel) {
            try phases.setPhase(.Restored);
            try std.testing.expect(point.handler != null);
            try std.testing.expect((try service.getSnippets("markdown")).len > 0);
            try point.acceptUsers(&.{});
            try std.testing.expectEqual(0, (try service.getSnippets("markdown")).len);
        }
        services.deinit();
        try phases.setPhase(.Restored);
        try std.testing.expect(point.handler == null);
        try std.testing.expect(!points.on_did_change_catalog.hasListeners());
    }
}
