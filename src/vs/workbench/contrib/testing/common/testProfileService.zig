// Port of the run-profile registration and default selection in
// src/vs/workbench/contrib/testing/common/testProfileService.ts.
const std = @import("std");
const types = @import("testTypes.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Allocator = std.mem.Allocator;

pub const TestProfileService = struct {
    allocator: Allocator,
    profiles: std.ArrayList(Profile) = .empty,
    on_did_change: Emitter(void),

    pub const Profile = struct {
        arena: std.heap.ArenaAllocator,
        dto: types.Value,
        controller_id: []const u8,
        id: i64,
        group: types.TestRunProfileBitset,
        is_default: bool,
        label: []const u8,
    };

    pub fn init(a: Allocator) TestProfileService {
        return .{ .allocator = a, .on_did_change = .init(a) };
    }

    pub fn deinit(self: *TestProfileService) void {
        for (self.profiles.items) |*profile| profile.arena.deinit();
        self.profiles.deinit(self.allocator);
        self.on_did_change.deinit();
    }

    pub fn get(self: *const TestProfileService, controller: []const u8, id: i64) ?*const Profile {
        const index = self.indexOf(controller, id) orelse return null;
        return &self.profiles.items[index];
    }

    fn indexOf(self: *const TestProfileService, controller: []const u8, id: i64) ?usize {
        for (self.profiles.items, 0..) |profile, index| {
            if (profile.id == id and std.mem.eql(u8, profile.controller_id, controller)) return index;
        }
        return null;
    }

    pub fn upsert(self: *TestProfileService, dto: types.Value) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const owned = try types.clone(arena.allocator(), dto);
        const controller = types.string(owned, "controllerId") orelse return error.InvalidProfile;
        const id = types.integer(owned, "profileId") orelse return error.InvalidProfile;
        const raw_group = types.integer(owned, "group") orelse return error.InvalidProfile;
        const group: types.TestRunProfileBitset = switch (raw_group) {
            2 => .run,
            4 => .debug,
            8 => .coverage,
            else => return error.InvalidProfile,
        };
        const entry: Profile = .{
            .arena = arena,
            .dto = owned,
            .controller_id = controller,
            .id = id,
            .group = group,
            .is_default = types.boolean(owned, "isDefault") orelse false,
            .label = types.string(owned, "label") orelse return error.InvalidProfile,
        };
        if (self.indexOf(controller, id)) |index| {
            self.profiles.items[index].arena.deinit();
            self.profiles.items[index] = entry;
        } else try self.profiles.append(self.allocator, entry);
        self.on_did_change.fire({}) catch {};
    }

    pub fn update(self: *TestProfileService, controller: []const u8, id: i64, patch: types.Value) !void {
        const profile = self.get(controller, id) orelse return;
        if (patch != .object) return error.InvalidProfile;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var dto = try types.clone(a, profile.dto);
        for (patch.object.keys(), patch.object.values()) |key, value| try dto.object.put(a, key, value);
        try self.upsert(dto);
    }

    pub fn remove(self: *TestProfileService, controller: []const u8, id: ?i64) void {
        var index: usize = 0;
        var changed = false;
        while (index < self.profiles.items.len) {
            const profile = self.profiles.items[index];
            if (std.mem.eql(u8, profile.controller_id, controller) and (id == null or profile.id == id.?)) {
                var removed = self.profiles.orderedRemove(index);
                removed.arena.deinit();
                changed = true;
            } else index += 1;
        }
        if (changed) self.on_did_change.fire({}) catch {};
    }

    /// Port of canUseProfileWithTest: root nodes may use every profile in
    /// their controller, and tagged profiles apply only to matching tests.
    pub fn canUseProfileWithTest(profile: *const Profile, id: []const u8, item: types.Value) bool {
        const test_id = @import("testId.zig");
        if (!std.mem.eql(u8, profile.controller_id, test_id.root(id))) return false;
        if (test_id.parent(id) == null) return true;
        const tag = types.string(profile.dto, "tag") orelse return true;
        const tags = types.field(item, "tags");
        if (tags != .array) return false;
        for (tags.array.items) |value| if (value == .string and std.mem.eql(u8, value.string, tag)) return true;
        return false;
    }

    pub fn defaultFor(self: *const TestProfileService, controller: []const u8, group: types.TestRunProfileBitset) ?*const Profile {
        var fallback: ?*const Profile = null;
        for (self.profiles.items) |*profile| {
            if (profile.group != group or !std.mem.eql(u8, profile.controller_id, controller)) continue;
            if (profile.is_default) return profile;
            if (fallback == null) fallback = profile;
        }
        return fallback;
    }
};

test "TestProfileService selects default by controller and run kind" {
    var service = TestProfileService.init(std.testing.allocator);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try service.upsert(try std.json.parseFromSliceLeaky(types.Value, a,
        \\{"controllerId":"fixture","profileId":1,"group":2,"label":"Run","isDefault":false}
    , .{}));
    try service.upsert(try std.json.parseFromSliceLeaky(types.Value, a,
        \\{"controllerId":"fixture","profileId":2,"group":2,"label":"Preferred","isDefault":true}
    , .{}));
    try std.testing.expectEqual(@as(i64, 2), service.defaultFor("fixture", .run).?.id);
    service.remove("fixture", 2);
    try std.testing.expectEqual(@as(i64, 1), service.defaultFor("fixture", .run).?.id);
}

test "TestProfileService: profile selection respects controller and test tags" {
    var service = TestProfileService.init(std.testing.allocator);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try service.upsert(try std.json.parseFromSliceLeaky(types.Value, a, "{\"controllerId\":\"go\",\"profileId\":12,\"group\":2,\"label\":\"Profile\",\"tag\":\"cpu\"}", .{}));
    const profile = service.get("go", 12).?;
    const tagged = try std.json.parseFromSliceLeaky(types.Value, a, "{\"tags\":[\"cpu\"]}", .{});
    const untagged = try std.json.parseFromSliceLeaky(types.Value, a, "{\"tags\":[]}", .{});
    try std.testing.expect(TestProfileService.canUseProfileWithTest(profile, "go", untagged));
    try std.testing.expect(TestProfileService.canUseProfileWithTest(profile, "go\x00test", tagged));
    try std.testing.expect(!TestProfileService.canUseProfileWithTest(profile, "go\x00test", untagged));
    try std.testing.expect(!TestProfileService.canUseProfileWithTest(profile, "other\x00test", tagged));
}
