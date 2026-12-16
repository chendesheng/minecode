// Port of the registry behavior of
// `src/vs/workbench/services/outline/browser/outlineService.ts`.
//
// The terminal returns a disposable outline handle immediately. Asynchronous
// provider results are delivered through IOutline.on_did_change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lifecycle = @import("../../../../base/common/lifecycle.zig");
const IDisposable = lifecycle.IDisposable;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const outline_mod = @import("outline.zig");
const OutlineEditor = outline_mod.OutlineEditor;
const OutlineTarget = outline_mod.OutlineTarget;
const IOutline = outline_mod.IOutline;
const IOutlineCreator = outline_mod.IOutlineCreator;

const services = @import("../../../../platform/instantiation/common/extensions.zig");

pub fn registerSingleton(registry: *services.SingletonRegistry) !void {
    try services.registerSingleton(registry, outline_mod.outline_service_id, .{
        .create = createService,
        .dispose = disposeService,
        .supports_delayed_instantiation = true,
    });
}

fn createService(allocator: Allocator, _: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !*outline_mod.IOutlineService {
    const instance = try allocator.create(OutlineService);
    instance.* = .init(allocator);
    instance.api = instance.interface();
    return &instance.api;
}

fn disposeService(allocator: Allocator, api: *outline_mod.IOutlineService) void {
    const instance: *OutlineService = @fieldParentPtr("api", api);
    instance.deinit();
    allocator.destroy(instance);
}

pub const CreatorEntry = struct {
    creator: IOutlineCreator,
    active: bool = true,
};

pub const OutlineService = struct {
    allocator: Allocator,
    creators: std.array_list.Managed(CreatorEntry),
    api: outline_mod.IOutlineService = undefined,
    on_did_change: Emitter(void),

    const Registration = struct {
        service: *OutlineService,
        index: usize,
    };

    pub fn init(allocator: Allocator) OutlineService {
        return .{
            .allocator = allocator,
            .creators = std.array_list.Managed(CreatorEntry).init(allocator),
            .on_did_change = Emitter(void).init(allocator),
        };
    }

    pub fn interface(self: *OutlineService) outline_mod.IOutlineService {
        const Adapter = struct {
            fn service(context: *anyopaque) *OutlineService {
                return @ptrCast(@alignCast(context));
            }
            fn matches(context: *anyopaque, editor: OutlineEditor) bool {
                return service(context).canCreateOutline(editor);
            }
            fn create(context: *anyopaque, editor: OutlineEditor, target: OutlineTarget) !?*IOutline {
                return service(context).createOutline(editor, target);
            }
            fn register(context: *anyopaque, creator: IOutlineCreator) !IDisposable {
                return service(context).registerOutlineCreator(creator);
            }
            fn notify(context: *anyopaque) void {
                service(context).notifyOutlineChanged();
            }
        };
        return .{
            .context = self,
            .on_did_change = &self.on_did_change,
            .can_create_outline = Adapter.matches,
            .create_outline = Adapter.create,
            .register_outline_creator = Adapter.register,
            .notify_outline_changed = Adapter.notify,
        };
    }

    pub fn deinit(self: *OutlineService) void {
        self.on_did_change.deinit();
        self.creators.deinit();
    }

    pub fn notifyOutlineChanged(self: *OutlineService) void {
        self.on_did_change.fire({}) catch {};
    }

    pub fn canCreateOutline(self: *const OutlineService, editor: OutlineEditor) bool {
        for (self.creators.items) |entry| {
            if (!entry.active) continue;
            if (entry.creator.matches(entry.creator.context, editor)) return true;
        }
        return false;
    }

    pub fn createOutline(
        self: *OutlineService,
        editor: OutlineEditor,
        target: OutlineTarget,
    ) !?*IOutline {
        for (self.creators.items) |entry| {
            if (!entry.active) continue;
            if (!entry.creator.matches(entry.creator.context, editor)) continue;
            return entry.creator.create_outline(entry.creator.context, editor, target);
        }
        return null;
    }

    /// Registers a creator and returns a disposable that deactivates exactly
    /// that creator. Entries stay in the list so a later unregistration never
    /// removes a different provider.
    pub fn registerOutlineCreator(self: *OutlineService, creator: IOutlineCreator) !IDisposable {
        const registration = try self.allocator.create(Registration);
        errdefer self.allocator.destroy(registration);
        try self.creators.append(.{ .creator = creator });
        registration.* = .{ .service = self, .index = self.creators.items.len - 1 };
        self.notifyOutlineChanged();
        return .{ .context = registration, .disposeFn = disposeRegistration };
    }

    fn disposeRegistration(context: *anyopaque) void {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const service = registration.service;
        if (registration.index < service.creators.items.len) {
            service.creators.items[registration.index].active = false;
        }
        service.allocator.destroy(registration);
        service.notifyOutlineChanged();
    }
};

test "OutlineService: matching, creation and unregistration" {
    const allocator = std.testing.allocator;
    var service = OutlineService.init(allocator);
    defer service.deinit();

    const Fake = struct {
        fn matches(_: *anyopaque, editor: OutlineEditor) bool {
            return editor.resource != null;
        }
        fn create(_: *anyopaque, editor: OutlineEditor, target: OutlineTarget) !?*IOutline {
            _ = editor;
            _ = target;
            return error.NotImplemented;
        }
    };
    const creator = IOutlineCreator{
        .context = &service,
        .matches = Fake.matches,
        .create_outline = Fake.create,
    };

    const editor = OutlineEditor{ .context = &service, .resource = "/tmp/a.zig", .language_id = "zig" };
    try std.testing.expect(!service.canCreateOutline(editor));
    const registration = try service.registerOutlineCreator(creator);
    try std.testing.expect(service.canCreateOutline(editor));
    registration.dispose();
    try std.testing.expect(!service.canCreateOutline(editor));
}
