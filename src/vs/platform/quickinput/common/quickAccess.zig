// Portable subset of `src/vs/platform/quickinput/common/quickAccess.ts`.
//
// Descriptors carry explicit Zig factories in place of decorated constructors.
// The registry keeps descriptor identities stable for controller caches.
// None of the three ported descriptors requires a context-key expression.
//
// Upstream `provide()` registers listeners on the picker and returns a
// disposable. The TUI keeps one persistent picker, so the host calls
// `refresh()`/`accept()` directly and providers return no disposable; a
// per-showing cancellation token still bounds stale work.

const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const cancellation = @import("../../../base/common/cancellation.zig");
const CancellationToken = cancellation.CancellationToken;
const quick_input = @import("quickInput.zig");
const QuickPick = @import("../browser/quickInput.zig").QuickPick;

pub const PickCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?[]const u8) anyerror!void,
};

pub const IQuickAccessController = struct {
    pick_file_fn: ?*const fn (*anyopaque, PickCallback) anyerror!void = null,
    context: *anyopaque,
    show_fn: *const fn (*anyopaque, []const u8) anyerror!void,

    pub fn pickFile(self: IQuickAccessController, callback: PickCallback) !void {
        try (self.pick_file_fn orelse return error.QuickAccessUnavailable)(self.context, callback);
    }

    pub fn show(self: IQuickAccessController, value: []const u8) !void {
        try self.show_fn(self.context, value);
    }
};

pub const Provider = struct {
    context_key: ?[]const u8 = null,
    context: *anyopaque,
    prefix: []const u8,
    placeholder: []const u8 = "",

    provide: *const fn (
        context: *anyopaque,
        picker: *QuickPick,
        token: CancellationToken,
    ) anyerror!void,
    refresh: *const fn (context: *anyopaque, picker: *QuickPick) anyerror!void,
    accept: *const fn (context: *anyopaque, picker: *QuickPick) anyerror!void,
    dispose: ?*const fn (context: *anyopaque) void = null,
};

pub const ProviderDescriptor = struct {
    context_key: ?[]const u8 = null,
    context: *anyopaque,
    prefix: []const u8,
    ctor: *const fn (*anyopaque, std.mem.Allocator) anyerror!Provider,
};

pub const Registry = struct {
    const Disposable = @import("../../../base/common/lifecycle.zig").IDisposable;
    const Registration = struct {
        registry: *Registry,
        descriptor: ProviderDescriptor,

        fn unregister(self: *Registration) void {
            if (self.registry.default_provider == &self.descriptor) self.registry.default_provider = null;
            for (self.registry.providers.items, 0..) |provider, i| {
                if (provider == &self.descriptor) {
                    _ = self.registry.providers.orderedRemove(i);
                    return;
                }
            }
        }
    };

    descriptors: std.heap.ArenaAllocator,
    providers: std.ArrayList(*const ProviderDescriptor) = .empty,
    default_provider: ?*const ProviderDescriptor = null,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .descriptors = .init(allocator) };
    }

    pub fn deinit(self: *Registry) void {
        self.descriptors.deinit();
    }

    pub fn registerQuickAccessProvider(self: *Registry, descriptor: ProviderDescriptor) !Disposable {
        const allocator = self.descriptors.allocator();
        const registration = try allocator.create(Registration);
        registration.* = .{ .registry = self, .descriptor = descriptor };
        if (descriptor.prefix.len == 0) {
            self.default_provider = &registration.descriptor;
        } else {
            try self.providers.append(allocator, &registration.descriptor);
            support_sort.stable(*const ProviderDescriptor, self.providers.items, {}, struct {
                fn lessThan(_: void, a: *const ProviderDescriptor, b: *const ProviderDescriptor) bool {
                    return a.prefix.len > b.prefix.len;
                }
            }.lessThan);
        }
        return .from(Registration, registration, Registration.unregister);
    }

    pub fn getQuickAccessProvider(self: *const Registry, value: []const u8) ?*const ProviderDescriptor {
        for (self.providers.items) |provider| {
            if (std.mem.startsWith(u8, value, provider.prefix)) return provider;
        }
        return self.default_provider;
    }
};

test "quickAccess: registry uses longest prefix and default fallback" {
    const Dummy = struct {
        fn create(_: *anyopaque, _: std.mem.Allocator) !Provider {
            return error.ShouldNotInstantiate;
        }
    };
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    _ = try registry.registerQuickAccessProvider(.{ .context = &registry, .prefix = "ext", .ctor = Dummy.create });
    const long = try registry.registerQuickAccessProvider(.{ .context = &registry, .prefix = "ext install", .ctor = Dummy.create });
    const default = try registry.registerQuickAccessProvider(.{ .context = &registry, .prefix = "", .ctor = Dummy.create });

    try std.testing.expectEqualStrings("", registry.getQuickAccessProvider("anything").?.prefix);
    try std.testing.expectEqualStrings("ext", registry.getQuickAccessProvider("ext").?.prefix);
    try std.testing.expectEqualStrings("ext install", registry.getQuickAccessProvider("ext install foo").?.prefix);
    long.dispose();
    try std.testing.expectEqualStrings("ext", registry.getQuickAccessProvider("ext install foo").?.prefix);
    default.dispose();
    try std.testing.expect(registry.getQuickAccessProvider("other") == null);
}
