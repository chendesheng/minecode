// Port of `vscode-json-languageservice/src/utils/propertyTree.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Container = enum {
    object,
    array,
};

pub const PropertyTree = struct {
    property_name: []const u8 = "",
    beginning_line_number: ?u32 = null,
    end_line_number: ?u32 = null,
    parent: ?*PropertyTree = null,
    comma_index: ?u32 = null,
    comma_line: ?u32 = null,
    line_where_to_add_comma: ?u32 = null,
    index_where_to_add_comma: ?u32 = null,
    type: ?Container = null,
    children_properties: std.ArrayListUnmanaged(*PropertyTree) = .empty,
    last_property: bool = false,
    no_key_name: bool = false,

    pub fn create(arena: Allocator, property_name: []const u8, beginning_line_number: ?u32) !*PropertyTree {
        const node = try arena.create(PropertyTree);
        node.* = .{
            .property_name = try arena.dupe(u8, property_name),
            .beginning_line_number = beginning_line_number,
        };
        return node;
    }

    pub fn addChildProperty(self: *PropertyTree, arena: Allocator, child: *PropertyTree) !*PropertyTree {
        child.parent = self;
        if (self.children_properties.items.len > 0) {
            var insertion_index: usize = 0;
            if (child.no_key_name) {
                insertion_index = self.children_properties.items.len;
            } else {
                const idx = binarySearchOnPropertyArray(self.children_properties.items, child);
                insertion_index = if (idx < 0) @intCast(-idx - 1) else @intCast(idx);
            }
            try self.children_properties.insert(arena, insertion_index, child);
        } else {
            try self.children_properties.append(arena, child);
        }
        return child;
    }
};

fn compareAsciiLower(a: []const u8, b: []const u8) i32 {
    const min_len = @min(a.len, b.len);
    for (0..min_len) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca < cb) return -1;
        if (ca > cb) return 1;
    }
    if (a.len < b.len) return -1;
    if (a.len > b.len) return 1;
    return 0;
}

fn binarySearchOnPropertyArray(arr: []const *PropertyTree, target: *const PropertyTree) isize {
    if (compareAsciiLower(target.property_name, arr[0].property_name) < 0) return 0;
    if (compareAsciiLower(target.property_name, arr[arr.len - 1].property_name) > 0) return @intCast(arr.len);

    var m: isize = 0;
    var n: isize = @intCast(arr.len - 1);
    while (m <= n) {
        const k: usize = @intCast((m + n) >> 1);
        const cmp = compareAsciiLower(target.property_name, arr[k].property_name);
        if (cmp > 0) {
            m = @as(isize, @intCast(k)) + 1;
        } else if (cmp < 0) {
            n = @as(isize, @intCast(k)) - 1;
        } else {
            return @intCast(k);
        }
    }
    return -m - 1;
}
