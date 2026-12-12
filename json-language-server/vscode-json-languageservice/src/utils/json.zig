// Port of `vscode-json-languageservice/src/utils/json.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const schema = @import("../jsonSchema.zig");

pub const LiteralStringifier = struct {
    context: ?*anyopaque = null,
    stringifyFn: *const fn (ctx: ?*anyopaque, allocator: Allocator, value: schema.SchemaValue) Allocator.Error![]u8,
};

pub fn defaultLiteralStringifier(_: ?*anyopaque, allocator: Allocator, value: schema.SchemaValue) Allocator.Error![]u8 {
    return schema.stringifySchemaValue(allocator, value);
}

pub fn stringifyObject(allocator: Allocator, value: schema.SchemaValue, indent: []const u8, literal_fn: LiteralStringifier) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try writeStringifiedObject(allocator, &out, value, indent, literal_fn);
    return out.toOwnedSlice(allocator);
}

fn writeStringifiedObject(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), value: schema.SchemaValue, indent: []const u8, literal_fn: LiteralStringifier) Allocator.Error!void {
    switch (value) {
        .array => |arr| {
            if (arr.items.len == 0) {
                try out.appendSlice(allocator, "[]");
                return;
            }
            const new_indent = try std.mem.concat(allocator, u8, &.{ indent, "\t" });
            defer allocator.free(new_indent);
            try out.appendSlice(allocator, "[\n");
            for (arr.items, 0..) |item, i| {
                try out.appendSlice(allocator, new_indent);
                try writeStringifiedObject(allocator, out, item, new_indent, literal_fn);
                if (i + 1 < arr.items.len) try out.append(allocator, ',');
                try out.append(allocator, '\n');
            }
            try out.appendSlice(allocator, indent);
            try out.append(allocator, ']');
        },
        .object => |obj| {
            if (obj.props.count() == 0) {
                try out.appendSlice(allocator, "{}");
                return;
            }
            const new_indent = try std.mem.concat(allocator, u8, &.{ indent, "\t" });
            defer allocator.free(new_indent);
            try out.appendSlice(allocator, "{\n");
            var it = obj.props.iterator();
            var idx: usize = 0;
            const total = obj.props.count();
            while (it.next()) |entry| : (idx += 1) {
                try out.appendSlice(allocator, new_indent);
                try jsonc.writeJsonString(allocator, out, entry.key_ptr.*);
                try out.appendSlice(allocator, ": ");
                try writeStringifiedObject(allocator, out, entry.value_ptr.*, new_indent, literal_fn);
                if (idx + 1 < total) try out.append(allocator, ',');
                try out.append(allocator, '\n');
            }
            try out.appendSlice(allocator, indent);
            try out.append(allocator, '}');
        },
        else => {
            const lit = try literal_fn.stringifyFn(literal_fn.context, allocator, value);
            defer allocator.free(lit);
            try out.appendSlice(allocator, lit);
        },
    }
}
