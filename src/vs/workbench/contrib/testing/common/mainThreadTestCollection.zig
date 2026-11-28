// Port of src/vs/workbench/contrib/testing/common/mainThreadTestCollection.ts.
// The collection
// accepts the extension host's incremental TestsDiffOp stream and owns all
// identifiers and item DTOs for the window lifetime.
const std = @import("std");
const types = @import("testTypes.zig");
const test_id = @import("testId.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Allocator = std.mem.Allocator;
const Value = types.Value;

pub const MainThreadTestCollection = struct {
    allocator: Allocator,
    items: std.StringArrayHashMapUnmanaged(Item) = .empty,
    tags: std.StringArrayHashMapUnmanaged(Tag) = .empty,
    pending_hosts: i64 = 0,
    on_did_process_diff: Emitter([]const Value),
    on_did_change: Emitter(void),

    pub const Item = struct {
        arena: std.heap.ArenaAllocator,
        dto: Value,
        id: []const u8,
        label: []const u8,
        expand: types.TestItemExpandState,
        retired: bool = false,

        pub fn item(self: *const Item) Value {
            return types.field(self.dto, "item");
        }
    };

    const Tag = struct { arena: std.heap.ArenaAllocator, dto: Value, id: []const u8 };

    pub fn init(a: Allocator) MainThreadTestCollection {
        return .{ .allocator = a, .on_did_process_diff = .init(a), .on_did_change = .init(a) };
    }

    pub fn deinit(self: *MainThreadTestCollection) void {
        for (self.items.values()) |*entry| entry.arena.deinit();
        self.items.deinit(self.allocator);
        for (self.tags.values()) |*tag| tag.arena.deinit();
        self.tags.deinit(self.allocator);
        self.on_did_process_diff.deinit();
        self.on_did_change.deinit();
    }

    pub fn removeController(self: *MainThreadTestCollection, id: []const u8) void {
        self.removeSubtree(id);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var diff: std.json.ObjectMap = .empty;
        diff.put(arena.allocator(), "op", .{ .integer = @backingInt(types.TestDiffOpType.remove) }) catch return;
        diff.put(arena.allocator(), "itemId", .{ .string = id }) catch return;
        self.on_did_process_diff.fire(&.{.{ .object = diff }}) catch {};
        self.on_did_change.fire({}) catch {};
    }

    pub fn getItem(self: *const MainThreadTestCollection, id: []const u8) ?*const Item {
        const index = self.items.getIndex(id) orelse return null;
        return &self.items.values()[index];
    }

    pub fn publishDiff(self: *MainThreadTestCollection, controller: []const u8, diff: []const Value) !void {
        for (diff) |operation| {
            switch (types.integer(operation, "op") orelse return error.InvalidTestDiff) {
                0 => {
                    const value = types.field(operation, "item");
                    const id = types.string(types.field(value, "item"), "extId") orelse return error.InvalidTestItem;
                    if (!std.mem.eql(u8, controller, test_id.root(id))) return error.InvalidTestItem;
                    try self.upsert(value, false);
                },
                1 => {
                    const patch = types.field(operation, "item");
                    const id = types.string(patch, "extId") orelse return error.InvalidTestItem;
                    if (!std.mem.eql(u8, controller, test_id.root(id))) return error.InvalidTestItem;
                    try self.updateItem(id, patch);
                },
                2 => {}, // DocumentSynced is forwarded to diff observers.
                3 => {
                    const id = types.string(operation, "itemId") orelse return error.InvalidTestItem;
                    if (!std.mem.eql(u8, controller, test_id.root(id))) return error.InvalidTestItem;
                    self.removeSubtree(id);
                },
                4 => self.pending_hosts += types.integer(operation, "amount") orelse 0,
                5 => {
                    const id = types.string(operation, "itemId") orelse continue;
                    if (self.items.getPtr(id)) |entry| entry.retired = true;
                },
                6 => try self.addTag(types.field(operation, "tag")),
                7 => {
                    const id = types.string(operation, "id") orelse continue;
                    if (self.tags.fetchOrderedRemove(id)) |tag| {
                        var retired = tag.value;
                        retired.arena.deinit();
                    }
                },
                else => return error.InvalidTestDiff,
            }
        }
        try self.on_did_process_diff.fire(diff);
        try self.on_did_change.fire({});
    }

    fn addTag(self: *MainThreadTestCollection, value: Value) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const dto = try types.clone(arena.allocator(), value);
        const id = types.string(dto, "id") orelse return error.InvalidTestTag;
        const entry = try self.tags.getOrPut(self.allocator, id);
        if (entry.found_existing) entry.value_ptr.arena.deinit();
        entry.key_ptr.* = id;
        entry.value_ptr.* = .{ .arena = arena, .dto = dto, .id = id };
    }

    fn upsert(self: *MainThreadTestCollection, value: Value, retired: bool) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const dto = try types.clone(arena.allocator(), value);
        const raw = types.field(dto, "item");
        const id = types.string(raw, "extId") orelse return error.InvalidTestItem;
        const expand_raw = types.integer(dto, "expand") orelse 0;
        const expand: types.TestItemExpandState = switch (expand_raw) {
            0 => .not_expandable,
            1 => .expandable,
            2 => .busy_expanding,
            3 => .expanded,
            else => return error.InvalidTestItem,
        };
        const entry = try self.items.getOrPut(self.allocator, id);
        const label = types.string(raw, "label") orelse {
            if (!entry.found_existing) _ = self.items.orderedRemove(id);
            return error.InvalidTestItem;
        };
        if (entry.found_existing) entry.value_ptr.arena.deinit();
        entry.key_ptr.* = id;
        entry.value_ptr.* = .{ .arena = arena, .dto = dto, .id = id, .label = label, .expand = expand, .retired = retired };
    }

    fn updateItem(self: *MainThreadTestCollection, id: []const u8, patch: Value) !void {
        const existing = self.items.get(id) orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var dto = try types.clone(a, existing.dto);
        if (types.integer(patch, "expand")) |expand| try dto.object.put(a, "expand", .{ .integer = expand });
        const item_patch = types.field(patch, "item");
        if (item_patch == .object) {
            const target = dto.object.getPtr("item") orelse return error.InvalidTestItem;
            for (item_patch.object.keys(), item_patch.object.values()) |key, value| {
                if (std.mem.eql(u8, key, "extId")) continue;
                try target.object.put(a, key, value);
            }
        }
        try self.upsert(dto, existing.retired);
    }

    fn removeSubtree(self: *MainThreadTestCollection, id: []const u8) void {
        // Descendants are removed from the end before the parent ID's
        // arena is released; siblings sharing a string prefix are untouched.
        var index = self.items.count();
        while (index > 0) {
            index -= 1;
            const key = self.items.keys()[index];
            if (!std.mem.eql(u8, key, id) and !test_id.isChild(id, key)) continue;
            const removed = self.items.fetchOrderedRemove(key).?;
            var item = removed.value;
            item.arena.deinit();
        }
    }

    /// A newly subscribed TestObserver receives the current collection in
    /// the same serialized Add/Tag wire format as incremental changes.
    pub fn reviverDiff(self: *const MainThreadTestCollection, a: Allocator) ![]const Value {
        var result: std.ArrayList(Value) = .empty;
        for (self.tags.values()) |tag| {
            var operation: std.json.ObjectMap = .empty;
            try operation.put(a, "op", .{ .integer = 6 });
            try operation.put(a, "tag", tag.dto);
            try result.append(a, .{ .object = operation });
        }
        for (self.items.values()) |entry| {
            var operation: std.json.ObjectMap = .empty;
            try operation.put(a, "op", .{ .integer = 0 });
            try operation.put(a, "item", entry.dto);
            try result.append(a, .{ .object = operation });
        }
        return result.items;
    }
};

test "MainThreadTestCollection applies add, partial update and subtree remove diffs" {
    var service = MainThreadTestCollection.init(std.testing.allocator);
    defer service.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const additions = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"op":0,"item":{"expand":3,"item":{"extId":"fixture","label":"Fixture"}}},{"op":0,"item":{"expand":1,"item":{"extId":"fixture\u0000suite","label":"Suite"}}},{"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000suite\u0000test","label":"Test"}}},{"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000suiteTwo","label":"Other"}}}]
    , .{});
    try service.publishDiff("fixture", additions.array.items);
    const update = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"op":1,"item":{"extId":"fixture\u0000suite","expand":3,"item":{"label":"Renamed","busy":true}}}]
    , .{});
    try service.publishDiff("fixture", update.array.items);
    try std.testing.expectEqualStrings("Renamed", service.getItem("fixture\x00suite").?.label);
    try std.testing.expectEqual(types.TestItemExpandState.expanded, service.getItem("fixture\x00suite").?.expand);
    const removal = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"op":3,"itemId":"fixture\u0000suite"}]
    , .{});
    try service.publishDiff("fixture", removal.array.items);
    try std.testing.expectEqual(@as(usize, 2), service.items.count());
    try std.testing.expect(service.getItem("fixture\x00suiteTwo") != null);
    try std.testing.expectEqual(@as(usize, 2), (try service.reviverDiff(a)).len);
    service.removeController("fixture");
    try std.testing.expectEqual(@as(usize, 0), service.items.count());
}
