// Port of ServiceIdentifier and ServicesAccessor from
// `src/vs/platform/instantiation/common/instantiation.ts`.
// Zig service identifiers carry their interface type at compile time.
pub fn ServiceIdentifier(comptime T: type, comptime name: []const u8) type {
    return struct {
        pub const Value = T;
        pub const id = name;
    };
}

pub const ServicesAccessor = struct {
    context: *anyopaque,
    scope: usize,
    resolve: *const fn (*anyopaque, usize, []const u8, []const u8) anyerror!*anyopaque,

    /// Typed substitute for injecting a service proxy. The returned reference
    /// borrows the descriptor owner, never the invocation-scoped accessor.
    pub fn getDelayed(self: ServicesAccessor, comptime Id: type) !@import("instantiationService.zig").DelayedService(Id) {
        const service = try self.get(@import("instantiationService.zig").instantiation_service_id);
        return service.getDelayed(Id);
    }

    pub fn get(self: ServicesAccessor, comptime Id: type) !*Id.Value {
        return @ptrCast(@alignCast(try self.resolve(self.context, self.scope, Id.id, @typeName(Id.Value))));
    }
};
