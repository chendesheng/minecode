// Port of controller registration and resolved run orchestration from
// src/vs/workbench/contrib/testing/common/testServiceImpl.ts.
// The window owns separate collection, profile and result services. A host
// callback represents the local extension-host controller transport.
const std = @import("std");
const types = @import("testTypes.zig");
const contracts = @import("testService.zig");
const Collection = @import("mainThreadTestCollection.zig").MainThreadTestCollection;
const Profiles = @import("testProfileService.zig").TestProfileService;
const Results = @import("testResultService.zig").TestResultService;
const LiveTestResult = @import("testResult.zig").LiveTestResult;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Allocator = std.mem.Allocator;
const Value = types.Value;

pub const TestService = struct {
    allocator: Allocator,
    collection: Collection,
    profiles: Profiles,
    results: Results,
    controllers: std.StringArrayHashMapUnmanaged(Controller) = .empty,
    on_did_change: Emitter(void),
    host: ?Host = null,
    run_requests: std.Io.Group = .init,
    run_window: ?*@import("../../../../base/common/windowDispatch.zig").Queue = null,

    pub const Host = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, Allocator, Value) anyerror!Value,
        notify: *const fn (*anyopaque, []const u8, []const Value) anyerror!void,
    };

    pub const Controller = struct {
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        label: []const u8,
        capabilities: i64,
    };

    pub fn init(a: Allocator, io: std.Io) TestService {
        return .{
            .allocator = a,
            .collection = .init(a),
            .profiles = .init(a),
            .results = .init(a, io),
            .on_did_change = .init(a),
        };
    }

    pub fn deinit(self: *TestService) void {
        self.cancelScheduledRuns();
        for (self.controllers.values()) |*controller| controller.arena.deinit();
        self.controllers.deinit(self.allocator);
        self.on_did_change.deinit();
        self.results.deinit();
        self.profiles.deinit();
        self.collection.deinit();
    }

    pub fn interface(self: *TestService) contracts.ITestService {
        return .{ .context = self, .collection = &self.collection, .register_fn = registerController, .update_fn = updateController, .unregister_fn = unregisterController, .publish_fn = publishDiff };
    }

    fn registerController(context: *anyopaque, id: []const u8, label: []const u8, capabilities: i64) !void {
        const self: *TestService = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_id = try a.dupe(u8, id);
        const owned_label = try a.dupe(u8, label);
        const controller: Controller = .{ .arena = arena, .id = owned_id, .label = owned_label, .capabilities = capabilities };
        const entry = try self.controllers.getOrPut(self.allocator, id);
        if (entry.found_existing) entry.value_ptr.arena.deinit();
        entry.key_ptr.* = controller.id;
        entry.value_ptr.* = controller;
        self.on_did_change.fire({}) catch {};
    }

    fn updateController(context: *anyopaque, id: []const u8, patch: Value) !void {
        const self: *TestService = @ptrCast(@alignCast(context));
        const controller = self.controllers.get(id) orelse return;
        try registerController(self, id, types.string(patch, "label") orelse controller.label, types.integer(patch, "capabilities") orelse controller.capabilities);
    }

    fn unregisterController(context: *anyopaque, id: []const u8) void {
        const self: *TestService = @ptrCast(@alignCast(context));
        const entry = self.controllers.fetchOrderedRemove(id) orelse return;
        var controller = entry.value;
        defer controller.arena.deinit();
        self.profiles.remove(controller.id, null);
        self.collection.removeController(controller.id);
        self.on_did_change.fire({}) catch {};
    }

    pub fn detachHost(self: *TestService) void {
        self.cancelScheduledRuns();
        self.host = null;
        while (self.controllers.count() > 0) unregisterController(self, self.controllers.keys()[self.controllers.count() - 1]);
    }

    fn publishDiff(context: *anyopaque, controller: []const u8, diff: []const Value) !void {
        const self: *TestService = @ptrCast(@alignCast(context));
        if (!self.controllers.contains(controller)) return error.UnknownTestController;
        try self.collection.publishDiff(controller, diff);
    }

    fn cancelScheduledRuns(self: *TestService) void {
        if (self.run_window) |window| self.run_requests.cancel(window.io);
        self.run_window = null;
    }

    pub fn scheduleRun(self: *TestService, window: *@import("../../../../base/common/windowDispatch.zig").Queue, value: Value) !void {
        const request = try self.allocator.create(RunRequest);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .arena = .init(self.allocator), .value = undefined };
        errdefer request.arena.deinit();
        request.value = try types.clone(request.arena.allocator(), value);
        self.run_window = window;
        try self.run_requests.concurrent(window.io, RunRequest.run, .{request});
    }

    const RunRequest = struct {
        owner: *TestService,
        arena: std.heap.ArenaAllocator,
        value: Value,
        fn run(self: *RunRequest) void {
            defer {
                self.arena.deinit();
                self.owner.allocator.destroy(self);
            }
            _ = self.owner.runResolvedTests(self.arena.allocator(), self.value) catch |err| {
                if (err != error.Canceled) std.log.scoped(.testing).warn("Test run failed: {s}", .{@errorName(err)});
            };
        }
    };

    pub fn runResolvedTests(self: *TestService, arena: Allocator, request: Value) !*LiveTestResult {
        const host = self.host orelse return error.ExtensionHostUnavailable;
        const targets = types.field(request, "targets");
        if (targets != .array) return error.InvalidTestRun;
        const result = try self.results.createResolvedRun(request);
        defer self.results.complete(result) catch {};
        var requests = std.json.Array.init(arena);
        const excludes = types.field(request, "exclude");
        for (targets.array.items) |target| {
            var entry: std.json.ObjectMap = .empty;
            const controller = types.string(target, "controllerId") orelse return error.InvalidTestRun;
            if (!self.controllers.contains(controller)) continue;
            try entry.put(arena, "runId", .{ .string = result.id });
            try entry.put(arena, "controllerId", .{ .string = controller });
            try entry.put(arena, "profileId", types.field(target, "profileId"));
            try entry.put(arena, "testIds", types.field(target, "testIds"));
            try entry.put(arena, "excludeExtIds", if (excludes == .array) excludes else .{ .array = std.json.Array.init(arena) });
            try requests.append(.{ .object = entry });
        }
        const response = try host.run(host.context, arena, .{ .array = requests });
        if (response == .array) for (response.array.items) |entry| {
            if (types.string(entry, "error")) |message| std.log.scoped(.testing).warn("Test run error: {s}", .{message});
        };
        return result;
    }

    pub fn expand(self: *TestService, id: []const u8, levels: i64) !void {
        const host = self.host orelse return error.ExtensionHostUnavailable;
        try host.notify(host.context, "$expandTest", &.{ .{ .string = id }, .{ .integer = levels } });
    }

    pub fn refresh(self: *TestService, controller: []const u8) !void {
        const host = self.host orelse return error.ExtensionHostUnavailable;
        try host.notify(host.context, "$refreshTests", &.{.{ .string = controller }});
    }

    pub fn cancel(self: *TestService, id: []const u8) !void {
        const host = self.host orelse return error.ExtensionHostUnavailable;
        try host.notify(host.context, "$cancelExtensionTestRun", &.{.{ .string = id }});
    }
};
