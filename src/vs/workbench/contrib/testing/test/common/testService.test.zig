// Port of the service fixture in src/vs/workbench/contrib/testing/test/common/testService.test.ts.
// Regression for context keys without a mounted Testing view.
const std = @import("std");
const testing = std.testing;
const TestService = @import("../../common/testServiceImpl.zig").TestService;
const keys = @import("../../../../../platform/contextkey/common/contextkey.zig");

test "TestService: provider capabilities and overlapping runs belong to their services" {
    var context = keys.ContextKeyService.init(testing.allocator);
    defer context.deinit();
    const api = context.interface();
    var service = TestService.init(testing.allocator, testing.io);
    defer service.deinit();
    try service.bindContextKeys(api);
    try service.results.bindContextKeys(api);
    try testing.expect(!api.getContextKeyValue("testing.hasAnyResults").boolean);
    try service.interface().registerTestController("a", "First", 1 << 1);
    try service.interface().registerTestController("b", "Second", 1 << 2);
    try testing.expectEqual(@as(f64, 2), api.getContextKeyValue("testing.providerCount").number);
    try testing.expect(api.getContextKeyValue("testing.canRefresh").boolean);
    try testing.expect(api.getContextKeyValue("testing.canGoToRelatedCode").boolean);
    service.interface().unregisterTestController("a");
    try testing.expect(!api.getContextKeyValue("testing.canRefresh").boolean);
    try testing.expect(api.getContextKeyValue("testing.canGoToRelatedCode").boolean);

    const first = try service.results.create("one", .null, false);
    const second = try service.results.create("two", .null, false);
    try testing.expect(api.getContextKeyValue("testing.hasAnyResults").boolean);
    try service.results.complete(first);
    try testing.expect(api.getContextKeyValue("testing.isRunning").boolean);
    try service.results.complete(second);
    try testing.expect(!api.getContextKeyValue("testing.isRunning").boolean);
    try testing.expect(api.getContextKeyValue("testing.hasAnyResults").boolean);
}
