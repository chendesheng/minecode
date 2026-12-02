// Port of the provider/session cases from
// `src/vs/workbench/services/authentication/test/browser/authenticationService.test.ts`.
const std = @import("std");
const storage = @import("../../../../../platform/storage/common/storage.zig");
const service_mod = @import("../../browser/authenticationService.zig");

test "getAccounts returns the first session account for each label in provider order" {
    const allocator = std.testing.allocator;
    const result = try service_mod.getAccounts(allocator, &.{
        .{ .id = "one", .label = "First" },
        .{ .id = "two", .label = "First" },
        .{ .id = "one", .label = "Second" },
    });
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("one", result[0].id);
    try std.testing.expectEqualStrings("First", result[0].label);
    try std.testing.expectEqualStrings("Second", result[1].label);
}

const Mock = struct {
    activate_calls: usize = 0,
    remove_calls: usize = 0,
    sessions: []const u8,

    fn transport(self: *Mock) service_mod.Transport {
        return .{ .context = self, .activate = activate, .get_sessions = getSessions, .remove_session = removeSession };
    }

    fn activate(context: *anyopaque, _: std.mem.Allocator, id: []const u8) !void {
        const self: *Mock = @ptrCast(@alignCast(context));
        if (id.len == 0) return error.InvalidProvider;
        self.activate_calls += 1;
    }

    fn getSessions(context: *anyopaque, arena: std.mem.Allocator, id: []const u8, _: ?std.json.Value, _: ?std.json.Value) !std.json.Value {
        const self: *Mock = @ptrCast(@alignCast(context));
        if (id.len == 0) return error.InvalidProvider;
        return std.json.parseFromSliceLeaky(std.json.Value, arena, self.sessions, .{});
    }

    fn removeSession(context: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !void {
        const self: *Mock = @ptrCast(@alignCast(context));
        self.remove_calls += 1;
    }
};

fn fixture(allocator: std.mem.Allocator, mock: *Mock) !struct { store: *storage.StorageService, service: *service_mod.AuthenticationService } {
    const store = try storage.StorageService.init(allocator);
    store.initialize();
    const service = try service_mod.AuthenticationService.init(allocator, mock.transport(), store.interface(), &.{});
    return .{ .store = store, .service = service };
}

test "authentication service registers providers and activates on demand" {
    const allocator = std.testing.allocator;
    var mock: Mock = .{ .sessions = "[]" };
    var ctx = try fixture(allocator, &mock);
    defer {
        ctx.service.deinit();
        ctx.store.deinit();
    }
    try ctx.service.register("github", "GitHub");
    try std.testing.expect(ctx.service.isRegistered("github"));
    try std.testing.expectEqualStrings("GitHub", ctx.service.label("github").?);
    try ctx.service.activate(allocator, "github");
    // A registered provider does not need the activation event.
    try std.testing.expectEqual(@as(usize, 0), mock.activate_calls);
    ctx.service.unregister("github");
    try std.testing.expect(!ctx.service.isRegistered("github"));
    try ctx.service.activate(allocator, "github");
    try std.testing.expectEqual(@as(usize, 1), mock.activate_calls);
}

test "authentication service enumerates accounts and signs out" {
    const allocator = std.testing.allocator;
    var mock: Mock = .{ .sessions = "[{\"id\":\"session-1\",\"account\":{\"id\":\"one\",\"label\":\"User\"}},{\"id\":\"session-2\",\"account\":{\"id\":\"two\",\"label\":\"User\"}},{\"id\":\"session-3\",\"account\":{\"id\":\"three\",\"label\":\"Other\"}}]" };
    var ctx = try fixture(allocator, &mock);
    defer {
        ctx.service.deinit();
        ctx.store.deinit();
    }
    try ctx.service.register("github", "GitHub");
    const accounts = try ctx.service.getAccounts(allocator, "github");
    defer {
        for (accounts) |account| {
            allocator.free(account.id);
            allocator.free(account.label);
        }
        allocator.free(accounts);
    }
    try std.testing.expectEqual(@as(usize, 2), accounts.len);
    try std.testing.expectEqualStrings("User", accounts[0].label);
    try std.testing.expectEqualStrings("Other", accounts[1].label);

    ctx.service.access.updateAllowedExtensions("github", "User", &.{
        .{ .id = "fixture.extension", .name = "Fixture", .allowed = true },
    });
    try std.testing.expectEqual(@as(?bool, true), ctx.service.access.isAccessAllowed("github", "User", "fixture.extension"));
    try ctx.service.signOut(allocator, "github", "User");
    try std.testing.expectEqual(@as(usize, 2), mock.remove_calls);
    try std.testing.expectEqual(@as(?bool, null), ctx.service.access.isAccessAllowed("github", "User", "fixture.extension"));
}
