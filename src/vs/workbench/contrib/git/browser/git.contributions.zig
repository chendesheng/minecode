// Port of `src/vs/workbench/contrib/git/browser/git.contributions.ts`.
// The per-window service collection resolves the delayed singleton on demand.
const Allocator = @import("std").mem.Allocator;
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const extensions = @import("../../../../platform/instantiation/common/extensions.zig");
const common = @import("../common/gitService.zig");
const GitService = @import("gitService.zig").GitService;

pub fn registerSingleton(registry: *extensions.SingletonRegistry) !void {
    try extensions.registerSingleton(registry, common.git_service_id, .{
        .create = create,
        .dispose = dispose,
        .supports_delayed_instantiation = true,
    });
}

const Instance = struct {
    service: GitService,
    api: common.IGitService,
};

fn create(allocator: Allocator, _: ServicesAccessor) !*common.IGitService {
    const instance = try allocator.create(Instance);
    instance.service = GitService.init(allocator);
    instance.api = instance.service.interface();
    return &instance.api;
}

fn dispose(allocator: Allocator, api: *common.IGitService) void {
    const instance: *Instance = @fieldParentPtr("api", api);
    instance.service.deinit();
    allocator.destroy(instance);
}
