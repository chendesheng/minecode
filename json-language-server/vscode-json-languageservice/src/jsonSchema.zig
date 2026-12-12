// Port of `vscode-json-languageservice/src/jsonSchema.ts`.
//
// Represents schema values with stable `*SchemaObject` pointer identity and
// non-enumerable hidden metadata fields (`original_id`, `dynamic_ref_info`,
// `anchor_maps`) stored directly on `SchemaObject`, separate from `props`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../jsonc-parser/src/main.zig");

pub const DynamicRefInfo = struct {
    target: ?*SchemaObject = null,
    name: ?[]const u8 = null,
    scope: ?*SchemaObject = null,
};

pub const AnchorMaps = struct {
    dynamic: std.StringHashMapUnmanaged(*SchemaObject) = .empty,
    local: std.StringHashMapUnmanaged(*SchemaObject) = .empty,
};

pub const SchemaValue = union(enum) {
    null,
    bool: bool,
    number: f64,
    string: []const u8,
    array: std.ArrayListUnmanaged(SchemaValue),
    object: *SchemaObject,

    /// Parses JSON/JSONC text directly into `SchemaValue` / `SchemaObject` inside
    /// `arena`, avoiding an intermediate `jsonc.JsonValue` heap tree and copy.
    /// Temporary parser stacks use `scratch` and are freed before returning.
    pub fn parseJson(
        arena: Allocator,
        scratch: Allocator,
        text: []const u8,
        errors: ?*std.ArrayListUnmanaged(jsonc.ParseError),
        options: jsonc.ParseOptions,
    ) Allocator.Error!?SchemaValue {
        const Frame = union(enum) {
            array: usize,
            object: *SchemaObject,
        };
        const State = struct {
            arena: Allocator,
            scratch: Allocator,
            errors: ?*std.ArrayListUnmanaged(jsonc.ParseError),
            current_property: ?[]const u8 = null,
            frames: std.ArrayListUnmanaged(Frame) = .empty,
            pending_keys: std.ArrayListUnmanaged(?[]const u8) = .empty,
            array_stack: std.ArrayListUnmanaged(SchemaValue) = .empty,

            fn deinit(self: *@This()) void {
                self.pending_keys.deinit(self.scratch);
                self.frames.deinit(self.scratch);
                self.array_stack.deinit(self.scratch);
            }

            fn attachToParent(self: *@This(), parent_idx: usize, key: ?[]const u8, val: SchemaValue) Allocator.Error!void {
                const parent = &self.frames.items[parent_idx];
                switch (parent.*) {
                    .array => {
                        try self.array_stack.append(self.scratch, val);
                    },
                    .object => |obj| {
                        if (key) |prop| {
                            try obj.props.put(self.arena, prop, val);
                        }
                    },
                }
            }

            pub fn onObjectBegin(self: *@This(), _: usize, _: usize, _: usize, _: usize, _: []const jsonc.Segment) anyerror!void {
                const key = self.current_property;
                self.current_property = null;
                try self.pending_keys.append(self.scratch, key);
                const so = try SchemaObject.create(self.arena);
                try self.frames.append(self.scratch, .{ .object = so });
            }

            pub fn onObjectProperty(self: *@This(), name: []const u8, _: usize, _: usize, _: usize, _: usize, _: []const jsonc.Segment) anyerror!void {
                self.current_property = try self.arena.dupe(u8, name);
            }

            pub fn onObjectEnd(self: *@This(), _: usize, _: usize, _: usize, _: usize) anyerror!void {
                self.current_property = null;
                const frame = self.frames.pop().?;
                const key = self.pending_keys.pop().?;
                try self.attachToParent(self.frames.items.len - 1, key, .{ .object = frame.object });
            }

            pub fn onArrayBegin(self: *@This(), _: usize, _: usize, _: usize, _: usize, _: []const jsonc.Segment) anyerror!void {
                const key = self.current_property;
                self.current_property = null;
                try self.pending_keys.append(self.scratch, key);
                try self.frames.append(self.scratch, .{ .array = self.array_stack.items.len });
            }

            pub fn onArrayEnd(self: *@This(), _: usize, _: usize, _: usize, _: usize) anyerror!void {
                self.current_property = null;
                const frame = self.frames.pop().?;
                const key = self.pending_keys.pop().?;
                const start = frame.array;
                const slice = self.array_stack.items[start..];
                const list: std.ArrayListUnmanaged(SchemaValue) = if (slice.len > 0)
                    std.ArrayListUnmanaged(SchemaValue).fromOwnedSlice(try self.arena.dupe(SchemaValue, slice))
                else
                    .empty;
                self.array_stack.shrinkRetainingCapacity(start);
                try self.attachToParent(self.frames.items.len - 1, key, .{ .array = list });
            }

            pub fn onLiteralValue(self: *@This(), val: jsonc.JsonValue, _: usize, _: usize, _: usize, _: usize, _: []const jsonc.Segment) anyerror!void {
                const key = self.current_property;
                self.current_property = null;
                const sv: SchemaValue = switch (val) {
                    .null => .null,
                    .bool => |b| .{ .bool = b },
                    .number => |n| .{ .number = n },
                    .string => |s| .{ .string = try self.arena.dupe(u8, s) },
                    else => .null,
                };
                try self.attachToParent(self.frames.items.len - 1, key, sv);
            }

            pub fn onError(self: *@This(), err_code: jsonc.ParseErrorCode, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
                if (self.errors) |errs| {
                    try errs.append(self.scratch, .{
                        .@"error" = err_code,
                        .offset = offset,
                        .length = length,
                        .start_line = start_line,
                        .start_character = start_character,
                    });
                }
            }
        };

        var state = State{
            .arena = arena,
            .scratch = scratch,
            .errors = errors,
        };
        defer state.deinit();
        try state.frames.append(scratch, .{ .array = 0 });

        _ = jsonc.visitWith(scratch, text, &state, options, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };

        if (state.array_stack.items.len == 0) return null;
        return state.array_stack.items[0];
    }

    pub fn fromJsonValue(arena: Allocator, val: jsonc.JsonValue) Allocator.Error!SchemaValue {
        return switch (val) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .number => |n| .{ .number = n },
            .string => |s| .{ .string = try arena.dupe(u8, s) },
            .array => |arr| blk: {
                var list: std.ArrayListUnmanaged(SchemaValue) = .empty;
                try list.ensureTotalCapacity(arena, arr.len);
                for (arr) |item| {
                    list.appendAssumeCapacity(try fromJsonValue(arena, item));
                }
                break :blk .{ .array = list };
            },
            .object => |obj| blk: {
                const so = try arena.create(SchemaObject);
                so.* = .{};
                var it = obj.iterator();
                while (it.next()) |entry| {
                    const k = try arena.dupe(u8, entry.key_ptr.*);
                    const v = try fromJsonValue(arena, entry.value_ptr.*);
                    try so.props.put(arena, k, v);
                }
                break :blk .{ .object = so };
            },
        };
    }

    pub fn toJsonValue(self: SchemaValue, allocator: Allocator) Allocator.Error!jsonc.JsonValue {
        return switch (self) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .number => |n| .{ .number = n },
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .array => |arr| blk: {
                const items = try allocator.alloc(jsonc.JsonValue, arr.items.len);
                var built: usize = 0;
                errdefer {
                    for (items[0..built]) |*it| it.deinit(allocator);
                    allocator.free(items);
                }
                for (arr.items, 0..) |item, i| {
                    items[i] = try item.toJsonValue(allocator);
                    built = i + 1;
                }
                break :blk .{ .array = items };
            },
            .object => |obj| blk: {
                var map: std.StringArrayHashMapUnmanaged(jsonc.JsonValue) = .empty;
                errdefer {
                    var it = map.iterator();
                    while (it.next()) |e| {
                        allocator.free(e.key_ptr.*);
                        e.value_ptr.deinit(allocator);
                    }
                    map.deinit(allocator);
                }
                var it = obj.props.iterator();
                while (it.next()) |entry| {
                    const k = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(k);
                    var v = try entry.value_ptr.toJsonValue(allocator);
                    errdefer v.deinit(allocator);
                    try map.put(allocator, k, v);
                }
                break :blk .{ .object = map };
            },
        };
    }

    /// Deep-clones a SchemaValue graph into `arena` while preserving object
    /// identity for cyclic or shared nodes and hidden metadata.
    pub fn deepClone(self: SchemaValue, arena: Allocator) Allocator.Error!SchemaValue {
        var visited: std.AutoHashMapUnmanaged(*SchemaObject, *SchemaObject) = .empty;
        defer visited.deinit(arena);
        return deepCloneInner(self, arena, &visited);
    }

    fn deepCloneInner(self: SchemaValue, arena: Allocator, visited: *std.AutoHashMapUnmanaged(*SchemaObject, *SchemaObject)) Allocator.Error!SchemaValue {
        return switch (self) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .number => |n| .{ .number = n },
            .string => |s| .{ .string = try arena.dupe(u8, s) },
            .array => |arr| blk: {
                var list: std.ArrayListUnmanaged(SchemaValue) = .empty;
                try list.ensureTotalCapacity(arena, arr.items.len);
                for (arr.items) |item| {
                    list.appendAssumeCapacity(try deepCloneInner(item, arena, visited));
                }
                break :blk .{ .array = list };
            },
            .object => |obj| .{ .object = try obj.deepCloneInner(arena, visited) },
        };
    }

    pub fn eql(a: SchemaValue, b: SchemaValue) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .bool => |v| v == b.bool,
            .number => |v| v == b.number,
            .string => |v| std.mem.eql(u8, v, b.string),
            .array => |arr| blk: {
                if (arr.items.len != b.array.items.len) break :blk false;
                for (arr.items, b.array.items) |x, y| {
                    if (!x.eql(y)) break :blk false;
                }
                break :blk true;
            },
            .object => |obj| blk: {
                const other = b.object;
                if (obj == other) break :blk true;
                if (obj.props.count() != other.props.count()) break :blk false;
                var it = obj.props.iterator();
                while (it.next()) |entry| {
                    const ov = other.props.get(entry.key_ptr.*) orelse break :blk false;
                    if (!entry.value_ptr.eql(ov)) break :blk false;
                }
                break :blk true;
            },
        };
    }

    pub fn eqlJsonValue(a: SchemaValue, b: jsonc.JsonValue) bool {
        return switch (a) {
            .null => b == .null,
            .bool => |v| b == .bool and v == b.bool,
            .number => |v| b == .number and v == b.number,
            .string => |v| b == .string and std.mem.eql(u8, v, b.string),
            .array => |arr| blk: {
                if (b != .array or arr.items.len != b.array.len) break :blk false;
                for (arr.items, b.array) |x, y| {
                    if (!x.eqlJsonValue(y)) break :blk false;
                }
                break :blk true;
            },
            .object => |obj| blk: {
                if (b != .object or obj.props.count() != b.object.count()) break :blk false;
                var it = obj.props.iterator();
                while (it.next()) |entry| {
                    const ov = b.object.get(entry.key_ptr.*) orelse break :blk false;
                    if (!entry.value_ptr.eqlJsonValue(ov)) break :blk false;
                }
                break :blk true;
            },
        };
    }
};

pub const SchemaObject = struct {
    props: std.StringArrayHashMapUnmanaged(SchemaValue) = .empty,
    /// Non-enumerable hidden metadata matching upstream `MergedJSONSchema`.
    original_id: ?[]const u8 = null,
    dynamic_ref_info: ?*DynamicRefInfo = null,
    anchor_maps: ?*AnchorMaps = null,

    pub fn create(arena: Allocator) Allocator.Error!*SchemaObject {
        const obj = try arena.create(SchemaObject);
        obj.* = .{};
        return obj;
    }

    pub fn createNotEmpty(arena: Allocator) Allocator.Error!*SchemaObject {
        const obj = try create(arena);
        const empty = try create(arena);
        try obj.props.put(arena, "not", .{ .object = empty });
        return obj;
    }

    pub fn shallowClone(self: *const SchemaObject, arena: Allocator) Allocator.Error!*SchemaObject {
        const copy = try create(arena);
        var it = self.props.iterator();
        while (it.next()) |entry| {
            try copy.props.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
        copy.original_id = self.original_id;
        copy.dynamic_ref_info = self.dynamic_ref_info;
        copy.anchor_maps = self.anchor_maps;
        return copy;
    }

    pub fn deepClone(self: *const SchemaObject, arena: Allocator) Allocator.Error!*SchemaObject {
        var visited: std.AutoHashMapUnmanaged(*SchemaObject, *SchemaObject) = .empty;
        defer visited.deinit(arena);
        return self.deepCloneInner(arena, &visited);
    }

    pub fn deepCloneInner(self: *const SchemaObject, arena: Allocator, visited: *std.AutoHashMapUnmanaged(*SchemaObject, *SchemaObject)) Allocator.Error!*SchemaObject {
        const self_mut: *SchemaObject = @constCast(self);
        if (visited.get(self_mut)) |existing| return existing;
        const copy = try create(arena);
        try visited.put(arena, self_mut, copy);
        var it = self.props.iterator();
        while (it.next()) |entry| {
            const k = try arena.dupe(u8, entry.key_ptr.*);
            const v = try SchemaValue.deepCloneInner(entry.value_ptr.*, arena, visited);
            try copy.props.put(arena, k, v);
        }
        if (self.original_id) |oid| copy.original_id = try arena.dupe(u8, oid);
        return copy;
    }

    pub fn has(self: *const SchemaObject, key: []const u8) bool {
        return self.props.contains(key);
    }

    pub fn get(self: *const SchemaObject, key: []const u8) ?SchemaValue {
        return self.props.get(key);
    }

    pub fn getString(self: *const SchemaObject, key: []const u8) ?[]const u8 {
        const v = self.props.get(key) orelse return null;
        return if (v == .string) v.string else null;
    }

    pub fn getBool(self: *const SchemaObject, key: []const u8) ?bool {
        const v = self.props.get(key) orelse return null;
        return if (v == .bool) v.bool else null;
    }

    pub fn getNumber(self: *const SchemaObject, key: []const u8) ?f64 {
        const v = self.props.get(key) orelse return null;
        return if (v == .number) v.number else null;
    }

    pub fn getArray(self: *const SchemaObject, key: []const u8) ?[]const SchemaValue {
        const v = self.props.get(key) orelse return null;
        return if (v == .array) v.array.items else null;
    }

    pub fn getObject(self: *const SchemaObject, key: []const u8) ?*SchemaObject {
        const v = self.props.get(key) orelse return null;
        return if (v == .object) v.object else null;
    }

    pub fn getSchemaId(self: *const SchemaObject) ?[]const u8 {
        return self.getString("$id") orelse self.getString("id") orelse self.original_id;
    }
};

/// Normalizes a `SchemaValue` (which may be a boolean schema `true`/`false` or
/// an object schema) to `*SchemaObject`.
pub fn asSchema(arena: Allocator, value: ?SchemaValue) Allocator.Error!?*SchemaObject {
    const v = value orelse return null;
    return switch (v) {
        .bool => |b| if (b) try SchemaObject.create(arena) else try SchemaObject.createNotEmpty(arena),
        .object => |obj| obj,
        else => null,
    };
}

pub fn stringifySchemaValue(allocator: Allocator, value: SchemaValue) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try writeSchemaValue(allocator, &out, value);
    return out.toOwnedSlice(allocator);
}

pub fn writeSchemaValue(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), value: SchemaValue) Allocator.Error!void {
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .number => |n| {
            if (std.math.isNan(n) or std.math.isInf(n)) {
                try out.appendSlice(allocator, "null");
            } else {
                var buf: [64]u8 = undefined;
                try out.appendSlice(allocator, jsonc.formatJsNumber(&buf, n));
            }
        },
        .string => |s| try jsonc.writeJsonString(allocator, out, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(allocator, ',');
                try writeSchemaValue(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            try out.append(allocator, '{');
            var it = obj.props.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try jsonc.writeJsonString(allocator, out, entry.key_ptr.*);
                try out.append(allocator, ':');
                try writeSchemaValue(allocator, out, entry.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
    }
}
