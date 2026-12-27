// Port of the live result service from
// src/vs/workbench/contrib/testing/common/testResultService.ts.
const std = @import("std");
const types = @import("testTypes.zig");
const LiveTestResult = @import("testResult.zig").LiveTestResult;
const ProfileService = @import("testProfileService.zig").TestProfileService;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Allocator = std.mem.Allocator;
const Value = types.Value;

const keys = @import("../../../../platform/contextkey/common/contextkey.zig");

pub const TestResultService = struct {
    has_results: ?keys.IContextKey = null,
    running: ?keys.IContextKey = null,
    allocator: Allocator,
    io: std.Io,
    runs: std.StringArrayHashMapUnmanaged(*LiveTestResult) = .empty,
    on_did_change: Emitter(void),
    on_completed: Emitter(*LiveTestResult),

    pub fn init(a: Allocator, io: std.Io) TestResultService {
        return .{ .allocator = a, .io = io, .on_did_change = .init(a), .on_completed = .init(a) };
    }

    pub fn bindContextKeys(self: *TestResultService, service: keys.IContextKeyService) !void {
        self.disposeContextKeys();
        errdefer self.disposeContextKeys();
        self.running = try service.createKey("testing.isRunning", .{ .boolean = false });
        self.has_results = try service.createKey("testing.hasAnyResults", .{ .boolean = false });
        self.has_results.?.set(.{ .boolean = self.runs.count() > 0 });
        self.updateIsRunning();
    }

    fn updateIsRunning(self: *TestResultService) void {
        const key = self.running orelse return;
        for (self.runs.values()) |run| {
            if (run.completed_at == null) return key.set(.{ .boolean = true });
        }
        key.set(.{ .boolean = false });
    }

    fn disposeContextKeys(self: *TestResultService) void {
        if (self.running) |key| key.dispose();
        if (self.has_results) |key| key.dispose();
        self.running = null;
        self.has_results = null;
    }

    pub fn deinit(self: *TestResultService) void {
        self.disposeContextKeys();
        for (self.runs.values()) |run| {
            run.deinit();
            self.allocator.destroy(run);
        }
        self.runs.deinit(self.allocator);
        self.on_did_change.deinit();
        self.on_completed.deinit();
    }

    pub fn get(self: *const TestResultService, id: []const u8) ?*LiveTestResult {
        return self.runs.get(id);
    }

    pub fn create(self: *TestResultService, id: []const u8, request: Value, persist: bool) !*LiveTestResult {
        if (self.get(id)) |run| return run;
        const run = try self.allocator.create(LiveTestResult);
        errdefer self.allocator.destroy(run);
        run.* = try LiveTestResult.init(self.allocator, id, request, persist);
        errdefer run.deinit();
        try self.runs.put(self.allocator, run.id, run);
        if (self.has_results) |key| key.set(.{ .boolean = true });
        if (self.running) |key| key.set(.{ .boolean = true });
        self.changed();
        return run;
    }

    pub fn createResolvedRun(self: *TestResultService, request: Value) !*LiveTestResult {
        var random: [16]u8 = undefined;
        self.io.random(&random);
        random[6] = (random[6] & 0x0f) | 0x40;
        random[8] = (random[8] & 0x3f) | 0x80;
        const text = std.fmt.bytesToHex(random, .lower);
        var uuid: [36]u8 = undefined;
        const id = try std.fmt.bufPrint(&uuid, "{s}-{s}-{s}-{s}-{s}", .{ text[0..8], text[8..12], text[12..16], text[16..20], text[20..32] });
        return self.create(id, request, true);
    }

    pub fn createExtensionRun(self: *TestResultService, profiles: *const ProfileService, dto: Value) !*LiveTestResult {
        const id = types.string(dto, "id") orelse return error.InvalidTestRun;
        const controller = types.string(dto, "controllerId") orelse return error.InvalidTestRun;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var request: std.json.ObjectMap = .empty;
        var targets = std.json.Array.init(a);
        var group: i64 = @backingInt(types.TestRunProfileBitset.run);
        if (types.integer(types.field(dto, "profile"), "id")) |profile_id| {
            if (profiles.get(controller, profile_id)) |profile| {
                group = @backingInt(profile.group);
                var target: std.json.ObjectMap = .empty;
                try target.put(a, "controllerId", .{ .string = controller });
                try target.put(a, "profileId", .{ .integer = profile.id });
                try target.put(a, "testIds", types.field(dto, "include"));
                try targets.append(.{ .object = target });
            }
        }
        try request.put(a, "group", .{ .integer = group });
        try request.put(a, "targets", .{ .array = targets });
        try request.put(a, "exclude", types.field(dto, "exclude"));
        try request.put(a, "continuous", .{ .bool = types.boolean(dto, "continuous") orelse false });
        try request.put(a, "preserveFocus", .{ .bool = types.boolean(dto, "preserveFocus") orelse true });
        return self.create(id, .{ .object = request }, types.boolean(dto, "persist") orelse true);
    }

    pub fn complete(self: *TestResultService, run: *LiveTestResult) !void {
        if (run.completed_at != null) return;
        try run.complete(@import("../../../../base/common/timeCompat.zig").milliTimestamp(self.io));
        self.updateIsRunning();
        try self.on_completed.fire(run);
        self.changed();
    }

    pub fn changed(self: *TestResultService) void {
        self.on_did_change.fire({}) catch {};
    }

    fn latestById(self: *const TestResultService, id: []const u8) ?*const LiveTestResult.Item {
        var index = self.runs.count();
        while (index > 0) {
            index -= 1;
            const item = self.runs.values()[index].items.getPtr(id) orelse continue;
            if (item.computed != .unset) return item;
        }
        return null;
    }

    pub fn durationById(self: *const TestResultService, id: []const u8) ?i64 {
        const item = self.latestById(id) orelse return null;
        return item.duration;
    }

    pub fn stateById(self: *const TestResultService, id: []const u8) types.TestResultState {
        const item = self.latestById(id) orelse return .unset;
        return item.computed;
    }
};
