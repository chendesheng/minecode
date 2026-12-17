// Local controller and run request contracts from
// src/vs/workbench/contrib/testing/common/testService.ts.
const std = @import("std");
const types = @import("testTypes.zig");
const Collection = @import("mainThreadTestCollection.zig").MainThreadTestCollection;

pub const test_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(ITestService, "testService");

pub const ITestService = struct {
    context: *anyopaque,
    collection: *Collection,
    register_fn: *const fn (*anyopaque, []const u8, []const u8, i64) anyerror!void,
    update_fn: *const fn (*anyopaque, []const u8, types.Value) anyerror!void,
    unregister_fn: *const fn (*anyopaque, []const u8) void,
    publish_fn: *const fn (*anyopaque, []const u8, []const types.Value) anyerror!void,

    pub fn registerTestController(self: ITestService, id: []const u8, label: []const u8, capabilities: i64) !void {
        try self.register_fn(self.context, id, label, capabilities);
    }
    pub fn updateController(self: ITestService, id: []const u8, patch: types.Value) !void {
        try self.update_fn(self.context, id, patch);
    }
    pub fn unregisterTestController(self: ITestService, id: []const u8) void {
        self.unregister_fn(self.context, id);
    }
    pub fn publishDiff(self: ITestService, controller: []const u8, diff: []const types.Value) !void {
        try self.publish_fn(self.context, controller, diff);
    }
};
