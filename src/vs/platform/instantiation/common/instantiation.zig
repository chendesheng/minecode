// Port of ServiceIdentifier and ServicesAccessor from
// `src/vs/platform/instantiation/common/instantiation.ts`.
// Zig service identifiers carry their interface type at compile time along
// with a comptime-hashed key and unique comptime type identity.
const std = @import("std");

/// Unique compile-time identity for a Zig type. Uses a static `var` anchor so
/// identical types share an address while distinct types remain distinct even
/// under identical-code-folding (ICF).
pub const TypeId = *const u8;

pub fn typeId(comptime T: type) TypeId {
    const Holder = struct {
        comptime {
            _ = T;
        }
        var anchor: u8 = 0;
    };
    return &Holder.anchor;
}

/// Service lookup key pairing the upstream string ID with its comptime Wyhash.
/// Equality checks the 64-bit hash and pointer identity before falling back to
/// byte comparison, preserving upstream string-ID equivalence with zero
/// runtime hashing on comptime identifiers.
pub const ServiceKey = struct {
    id: []const u8,
    hash: u64,

    pub fn from(comptime name: []const u8) ServiceKey {
        return .{
            .id = name,
            .hash = comptime std.hash.Wyhash.hash(0, name),
        };
    }

    pub fn fromRuntime(name: []const u8) ServiceKey {
        return .{
            .id = name,
            .hash = std.hash.Wyhash.hash(0, name),
        };
    }

    pub fn eql(a: ServiceKey, b: ServiceKey) bool {
        if (a.hash != b.hash) return false;
        if (a.id.ptr == b.id.ptr and a.id.len == b.id.len) return true;
        return std.mem.eql(u8, a.id, b.id);
    }

    pub const HashContext = struct {
        pub fn hash(_: @This(), key: ServiceKey) u64 {
            return key.hash;
        }

        pub fn eql(_: @This(), a: ServiceKey, b: ServiceKey) bool {
            return ServiceKey.eql(a, b);
        }
    };
};

pub fn ServiceIdentifier(comptime T: type, comptime name: []const u8) type {
    return struct {
        pub const Value = T;
        pub const id: []const u8 = name;
        pub const key: ServiceKey = ServiceKey.from(name);
        pub const value_type: TypeId = typeId(T);
    };
}

pub const ServicesAccessor = struct {
    service: *@import("instantiationService.zig").InstantiationService,
    scope: usize,

    /// Typed substitute for injecting a service proxy. The returned reference
    /// borrows the descriptor owner, never the invocation-scoped accessor.
    pub fn getDelayed(self: ServicesAccessor, comptime Id: type) !@import("instantiationService.zig").DelayedService(Id) {
        return self.service.getDelayedScoped(self.scope, Id);
    }

    pub fn get(self: ServicesAccessor, comptime Id: type) !*Id.Value {
        return @ptrCast(@alignCast(try self.service.resolveScoped(self.scope, Id.key, Id.value_type)));
    }
};
