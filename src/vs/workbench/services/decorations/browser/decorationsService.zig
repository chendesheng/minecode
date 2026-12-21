// Port of src/vs/workbench/services/decorations/browser/decorationsService.ts.
// Synchronous file providers only. The window coalesces presentation requests
// for changed labels. Async providers, badge rules and folder bubbling remain
// outside this subset.
const std = @import("std");
const event = @import("../../../../base/common/event.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const decorations = @import("../common/decorations.zig");

pub const DecorationsService = struct {
    allocator: std.mem.Allocator,
    providers: std.ArrayList(*Registration) = .empty,
    on_did_change_decorations: event.Emitter(?std.Uri),

    const Registration = struct {
        service: *DecorationsService,
        provider: decorations.IDecorationsProvider,
        listener: event.SignalSubscription,

        fn dispose(self: *Registration) void {
            const service = self.service;
            self.listener.dispose();
            const index = std.mem.indexOfScalar(*Registration, service.providers.items, self).?;
            _ = service.providers.orderedRemove(index);
            service.allocator.destroy(self);
            service.on_did_change_decorations.fire(null) catch {};
        }
    };

    pub fn init(allocator: std.mem.Allocator) DecorationsService {
        return .{ .allocator = allocator, .on_did_change_decorations = .init(allocator) };
    }

    pub fn deinit(self: *DecorationsService) void {
        while (self.providers.getLastOrNull()) |registration| registration.dispose();
        self.providers.deinit(self.allocator);
        self.on_did_change_decorations.deinit();
    }

    pub fn interface(self: *DecorationsService) decorations.IDecorationsService {
        return .{ .context = self, .on_did_change_decorations = &self.on_did_change_decorations, .get_decoration = getDecoration };
    }

    pub fn registerDecorationsProvider(self: *DecorationsService, provider: decorations.IDecorationsProvider) !IDisposable {
        const registration = try self.allocator.create(Registration);
        errdefer self.allocator.destroy(registration);
        const listener = try provider.on_did_change.listenDisposable(self, onDidChange);
        errdefer listener.dispose();
        registration.* = .{ .service = self, .provider = provider, .listener = listener };
        try self.providers.insert(self.allocator, 0, registration);
        self.on_did_change_decorations.fire(null) catch {};
        return .from(Registration, registration, Registration.dispose);
    }

    fn onDidChange(resource: std.Uri, self: *DecorationsService) !void {
        try self.on_did_change_decorations.fire(resource);
    }

    fn getDecoration(context: *anyopaque, resource: std.Uri) ?decorations.IDecorationData {
        const self: *DecorationsService = @ptrCast(@alignCast(context));
        var result: ?decorations.IDecorationData = null;
        for (self.providers.items) |registration| {
            const provider = registration.provider;
            const data = provider.provide_decorations(provider.context, resource) orelse continue;
            if (result == null) result = data;
            if (result.?.color == null) result.?.color = data.color;
            if (data.strikethrough) result.?.strikethrough = true;
        }
        return result;
    }
};
