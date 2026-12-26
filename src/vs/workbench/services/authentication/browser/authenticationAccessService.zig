// Port of `src/vs/workbench/services/authentication/browser/authenticationAccessService.ts`.
//
// Grants are account-scoped, not scope-scoped: once an extension is allowed to
// use an account, the provider decides which scopes it can issue. The allow
// list persists in application-scope storage so a restart does not re-prompt.
// Product-trusted extensions are merged on read and never written back.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const storage = @import("../../../../platform/storage/common/storage.zig");

pub const AllowedExtension = struct {
    id: []const u8,
    name: []const u8 = "",
    allowed: ?bool = null,
    trusted: bool = false,
};

pub const Change = struct {
    provider_id: []const u8,
    account_name: []const u8,
};

const StoredExtension = struct {
    id: []const u8,
    name: []const u8 = "",
    allowed: ?bool = null,
};

pub const AuthenticationAccessService = struct {
    allocator: Allocator,
    storage: storage.IStorageService,
    trusted: []const []const u8 = &.{},
    /// Port of `productService.trustedExtensionAuthAccess`: either a flat
    /// array of extension ids or a map from provider id to extension ids.
    trusted_product: ?std.json.Value = null,
    onDidChangeExtensionSessionAccess: Emitter(Change),

    pub fn init(allocator: Allocator, storage_service: storage.IStorageService, trusted: []const []const u8) !*AuthenticationAccessService {
        const self = try allocator.create(AuthenticationAccessService);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .storage = storage_service,
            .trusted = trusted,
            .onDidChangeExtensionSessionAccess = Emitter(Change).init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *AuthenticationAccessService) void {
        self.onDidChangeExtensionSessionAccess.deinit();
        self.allocator.destroy(self);
    }

    pub fn setTrustedProductAccess(self: *AuthenticationAccessService, value: ?std.json.Value) void {
        self.trusted_product = value;
    }

    /// `true`/`false` when the user made a permanent choice (or product
    /// config trusts the extension), `null` when no choice exists yet.
    pub fn isAccessAllowed(self: *AuthenticationAccessService, provider_id: []const u8, account_name: []const u8, extension_id: []const u8) ?bool {
        if (self.isTrusted(provider_id, extension_id)) return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const list = self.readAllowedExtensions(arena.allocator(), provider_id, account_name) catch |err| {
            std.log.scoped(.authentication).warn("could not read allowed extensions: {s}", .{@errorName(err)});
            return null;
        };
        for (list) |extension| {
            if (!std.ascii.eqlIgnoreCase(extension.id, extension_id)) continue;
            return extension.allowed orelse true;
        }
        return null;
    }

    /// Strings are allocated in `allocator` (usually a caller arena).
    pub fn readAllowedExtensions(self: *AuthenticationAccessService, allocator: Allocator, provider_id: []const u8, account_name: []const u8) ![]AllowedExtension {
        const key = try storageKey(allocator, provider_id, account_name);
        defer allocator.free(key);
        var result: std.ArrayList(AllowedExtension) = .empty;
        if (self.storage.get(key, .application, null)) |text| {
            const parsed = std.json.parseFromSlice([]StoredExtension, allocator, text, .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = true,
            }) catch null;
            if (parsed) |document| {
                defer document.deinit();
                for (document.value) |extension| {
                    try result.append(allocator, .{
                        .id = try allocator.dupe(u8, extension.id),
                        .name = try allocator.dupe(u8, extension.name),
                        .allowed = extension.allowed,
                    });
                }
            }
        }
        for (self.trusted) |trusted_id| try appendTrusted(allocator, &result, trusted_id);
        if (self.trusted_product) |product| switch (product) {
            .array => |trusted_ids| for (trusted_ids.items) |item| {
                if (item == .string) try appendTrusted(allocator, &result, item.string);
            },
            .object => |providers| if (providers.get(provider_id)) |provider_trust| switch (provider_trust) {
                .array => |trusted_ids| for (trusted_ids.items) |item| {
                    if (item == .string) try appendTrusted(allocator, &result, item.string);
                },
                else => {},
            },
            else => {},
        };
        return result.toOwnedSlice(allocator);
    }

    pub fn updateAllowedExtensions(self: *AuthenticationAccessService, provider_id: []const u8, account_name: []const u8, extensions: []const AllowedExtension) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var list = self.readAllowedExtensions(a, provider_id, account_name) catch |err| {
            std.log.scoped(.authentication).warn("could not update allowed extensions: {s}", .{@errorName(err)});
            return;
        };
        for (extensions) |extension| {
            const id = lowerCase(a, extension.id) catch return;
            var found = false;
            for (list) |*existing| {
                if (!std.ascii.eqlIgnoreCase(existing.id, id)) continue;
                existing.allowed = extension.allowed;
                if (extension.name.len != 0 and !std.mem.eql(u8, extension.name, id) and !std.mem.eql(u8, existing.name, extension.name)) {
                    existing.name = a.dupe(u8, extension.name) catch existing.name;
                }
                found = true;
                break;
            }
            if (!found) {
                list = a.realloc(list, list.len + 1) catch return;
                const name = a.dupe(u8, extension.name) catch return;
                list[list.len - 1] = .{ .id = id, .name = name, .allowed = extension.allowed };
            }
        }
        var stored: std.ArrayList(StoredExtension) = .empty;
        for (list) |extension| {
            if (extension.trusted) continue;
            stored.append(a, .{ .id = extension.id, .name = extension.name, .allowed = extension.allowed }) catch return;
        }
        const key = storageKey(a, provider_id, account_name) catch return;
        const bytes = std.json.Stringify.valueAlloc(a, stored.items, .{}) catch return;
        self.storage.store(key, .{ .string = bytes }, .application, .user) catch |err| {
            std.log.scoped(.authentication).warn("could not persist account access: {s}", .{@errorName(err)});
            return;
        };
        self.onDidChangeExtensionSessionAccess.fire(.{ .provider_id = provider_id, .account_name = account_name }) catch |err| {
            std.log.scoped(.authentication).warn("account access listener failed: {s}", .{@errorName(err)});
        };
    }

    pub fn removeAllowedExtensions(self: *AuthenticationAccessService, provider_id: []const u8, account_name: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const key = storageKey(arena.allocator(), provider_id, account_name) catch return;
        self.storage.remove(key, .application);
        self.onDidChangeExtensionSessionAccess.fire(.{ .provider_id = provider_id, .account_name = account_name }) catch |err| {
            std.log.scoped(.authentication).warn("account access listener failed: {s}", .{@errorName(err)});
        };
    }

    fn isTrusted(self: *AuthenticationAccessService, provider_id: []const u8, extension_id: []const u8) bool {
        for (self.trusted) |trusted_id| {
            if (std.ascii.eqlIgnoreCase(trusted_id, extension_id)) return true;
        }
        const product = self.trusted_product orelse return false;
        return switch (product) {
            .array => |ids| containsExtension(ids.items, extension_id),
            .object => |providers| if (providers.get(provider_id)) |provider_trust| switch (provider_trust) {
                .array => |ids| containsExtension(ids.items, extension_id),
                else => false,
            } else false,
            else => false,
        };
    }

    fn containsExtension(items: []const std.json.Value, extension_id: []const u8) bool {
        for (items) |item| {
            if (item == .string and std.ascii.eqlIgnoreCase(item.string, extension_id)) return true;
        }
        return false;
    }
};

fn appendTrusted(allocator: Allocator, result: *std.ArrayList(AllowedExtension), trusted_id: []const u8) !void {
    for (result.items) |*extension| {
        if (!std.ascii.eqlIgnoreCase(extension.id, trusted_id)) continue;
        extension.allowed = true;
        extension.trusted = true;
        return;
    }
    try result.append(allocator, .{
        .id = try lowerCase(allocator, trusted_id),
        .name = try allocator.dupe(u8, trusted_id),
        .allowed = true,
        .trusted = true,
    });
}

fn storageKey(allocator: Allocator, provider_id: []const u8, account_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ provider_id, account_name });
}

fn lowerCase(allocator: Allocator, value: []const u8) ![]const u8 {
    const result = try allocator.alloc(u8, value.len);
    for (value, 0..) |byte, index| result[index] = std.ascii.toLower(byte);
    return result;
}
