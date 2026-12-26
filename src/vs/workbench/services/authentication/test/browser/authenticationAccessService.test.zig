// Port of `src/vs/workbench/services/authentication/test/browser/authenticationAccessService.test.ts`.
const std = @import("std");
const storage = @import("../../../../../platform/storage/common/storage.zig");
const access = @import("../../browser/authenticationAccessService.zig");

const Fixture = struct {
    allocator: std.mem.Allocator,
    storage: *storage.StorageService,
    service: *access.AuthenticationAccessService,

    fn init(allocator: std.mem.Allocator, trusted: []const []const u8) !Fixture {
        const store = try storage.StorageService.init(allocator);
        store.initialize();
        const service = try access.AuthenticationAccessService.init(allocator, store.interface(), trusted);
        return .{ .allocator = allocator, .storage = store, .service = service };
    }

    fn deinit(self: *Fixture) void {
        self.service.deinit();
        self.storage.deinit();
    }
};

test "access service returns undefined for an unknown extension" {
    var fixture = try Fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    try std.testing.expectEqual(@as(?bool, null), fixture.service.isAccessAllowed("github", "user@example.com", "unknown-extension"));
}

test "access service trusts product extensions case-insensitively" {
    var fixture = try Fixture.init(std.testing.allocator, &.{"Trusted.Extension"});
    defer fixture.deinit();
    try std.testing.expectEqual(@as(?bool, true), fixture.service.isAccessAllowed("github", "user@example.com", "trusted.extension"));
    const list = try fixture.service.readAllowedExtensions(std.testing.allocator, "github", "user@example.com");
    defer {
        for (list) |entry| {
            std.testing.allocator.free(entry.id);
            std.testing.allocator.free(entry.name);
        }
        std.testing.allocator.free(list);
    }
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expect(list[0].trusted);
    try std.testing.expectEqualStrings("trusted.extension", list[0].id);
    try std.testing.expectEqualStrings("Trusted.Extension", list[0].name);
}

test "access service stores and updates a user decision" {
    var fixture = try Fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    fixture.service.updateAllowedExtensions("github", "user@example.com", &.{
        .{ .id = "Stored.Extension", .name = "Stored Extension", .allowed = false },
    });
    try std.testing.expectEqual(@as(?bool, false), fixture.service.isAccessAllowed("github", "user@example.com", "stored.extension"));

    fixture.service.updateAllowedExtensions("github", "user@example.com", &.{
        .{ .id = "stored.extension", .name = "Renamed", .allowed = true },
    });
    try std.testing.expectEqual(@as(?bool, true), fixture.service.isAccessAllowed("github", "user@example.com", "stored.extension"));

    // The decision is read back through application storage, so a new service
    // over the same storage sees it without an in-memory cache.
    const second = try access.AuthenticationAccessService.init(std.testing.allocator, fixture.storage.interface(), &.{});
    defer second.deinit();
    try std.testing.expectEqual(@as(?bool, true), second.isAccessAllowed("github", "user@example.com", "stored.extension"));
    try std.testing.expectEqual(@as(?bool, null), second.isAccessAllowed("github", "other@example.com", "stored.extension"));
}

test "access service treats legacy entries without allowed as allowed" {
    var fixture = try Fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const legacy = "[{\"id\":\"legacy.extension\",\"name\":\"Legacy Extension\"}]";
    try fixture.storage.store("github-user@example.com", .{ .string = legacy }, .application, .user);
    try std.testing.expectEqual(@as(?bool, true), fixture.service.isAccessAllowed("github", "user@example.com", "legacy.extension"));
}

test "access service product trust takes precedence over a stored denial" {
    var fixture = try Fixture.init(std.testing.allocator, &.{"product.extension"});
    defer fixture.deinit();
    fixture.service.updateAllowedExtensions("github", "user@example.com", &.{
        .{ .id = "product.extension", .name = "Product", .allowed = false },
    });
    try std.testing.expectEqual(@as(?bool, true), fixture.service.isAccessAllowed("github", "user@example.com", "product.extension"));
}

test "access service supports per-provider product trust" {
    var fixture = try Fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const trusted = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"github":["GitHub.copilot"],"github-enterprise":["GitHub.copilot"]}
    , .{});
    defer trusted.deinit();
    fixture.service.setTrustedProductAccess(trusted.value);
    try std.testing.expectEqual(@as(?bool, true), fixture.service.isAccessAllowed("github", "user@example.com", "github.copilot"));
    try std.testing.expectEqual(@as(?bool, true), fixture.service.isAccessAllowed("github-enterprise", "user@example.com", "GitHub.copilot"));
    try std.testing.expectEqual(@as(?bool, null), fixture.service.isAccessAllowed("microsoft", "user@example.com", "GitHub.copilot"));
    const list = try fixture.service.readAllowedExtensions(std.testing.allocator, "github", "user@example.com");
    defer {
        for (list) |entry| {
            std.testing.allocator.free(entry.id);
            std.testing.allocator.free(entry.name);
        }
        std.testing.allocator.free(list);
    }
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expect(list[0].trusted);
    try std.testing.expectEqualStrings("github.copilot", list[0].id);
    try std.testing.expectEqualStrings("GitHub.copilot", list[0].name);
}

test "access service removes all user grants for an account" {
    var fixture = try Fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    fixture.service.updateAllowedExtensions("github", "user@example.com", &.{
        .{ .id = "one.extension", .name = "One", .allowed = true },
        .{ .id = "two.extension", .name = "Two", .allowed = false },
    });
    try std.testing.expectEqual(@as(?bool, true), fixture.service.isAccessAllowed("github", "user@example.com", "one.extension"));
    fixture.service.removeAllowedExtensions("github", "user@example.com");
    try std.testing.expectEqual(@as(?bool, null), fixture.service.isAccessAllowed("github", "user@example.com", "one.extension"));
    try std.testing.expectEqual(@as(?bool, null), fixture.service.isAccessAllowed("github", "user@example.com", "two.extension"));
}

test "access service change events identify the provider and account" {
    var fixture = try Fixture.init(std.testing.allocator, &.{});
    defer fixture.deinit();
    const Listener = struct {
        count: usize = 0,
        provider: []const u8 = "",
        account: []const u8 = "",
        fn fire(change: access.Change, self: *@This()) !void {
            self.count += 1;
            self.provider = change.provider_id;
            self.account = change.account_name;
        }
    };
    var listener: Listener = .{};
    _ = try fixture.service.onDidChangeExtensionSessionAccess.listen(&listener, Listener.fire);
    fixture.service.updateAllowedExtensions("github", "user@example.com", &.{
        .{ .id = "one.extension", .name = "One", .allowed = true },
    });
    try std.testing.expectEqual(@as(usize, 1), listener.count);
    try std.testing.expectEqualStrings("github", listener.provider);
    try std.testing.expectEqualStrings("user@example.com", listener.account);
}
