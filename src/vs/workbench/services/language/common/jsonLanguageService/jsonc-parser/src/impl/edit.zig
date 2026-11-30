// Port of `node-jsonc-parser/src/impl/edit.ts`.
//
// All offsets and lengths are 0-based UTF-8 byte counts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const main = @import("../main.zig");
const Edit = main.Edit;
const JsonValue = main.JsonValue;
const ModificationOptions = main.ModificationOptions;
const Node = main.Node;
const ParseError = main.ParseError;
const Segment = main.Segment;
const format_mod = @import("format.zig");
const parser_mod = @import("parser.zig");

pub const EditError = error{
    CannotDeleteInEmptyDocument,
    MalformedAst,
    InvalidArrayIndex,
    InvalidParentType,
    OverlappingEdit,
} || Allocator.Error;

pub fn removeProperty(allocator: Allocator, text: []const u8, path: []const Segment, options: ModificationOptions) EditError![]Edit {
    return setProperty(allocator, text, path, null, options);
}

pub fn setProperty(allocator: Allocator, text: []const u8, original_path: []const Segment, value_in: ?JsonValue, options: ModificationOptions) EditError![]Edit {
    var path_len = original_path.len;
    var errors: std.ArrayListUnmanaged(ParseError) = .empty;
    defer errors.deinit(allocator);
    const root = parser_mod.parseTree(allocator, text, &errors, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    defer if (root) |r| r.deinit(allocator);

    var owned_val: ?JsonValue = if (value_in) |v| try v.clone(allocator) else null;
    defer if (owned_val) |*v| v.deinit(allocator);

    var parent: ?*const Node = null;
    var last_segment: ?Segment = null;

    while (path_len > 0) {
        path_len -= 1;
        last_segment = original_path[path_len];
        parent = parser_mod.findNodeAtLocation(root, original_path[0..path_len]);
        if (parent == null and owned_val != null) {
            const inner = owned_val.?;
            owned_val = null;
            switch (last_segment.?) {
                .property => |key| {
                    var obj: std.StringArrayHashMapUnmanaged(JsonValue) = .empty;
                    errdefer {
                        var it = obj.iterator();
                        while (it.next()) |e| {
                            allocator.free(e.key_ptr.*);
                            e.value_ptr.deinit(allocator);
                        }
                        obj.deinit(allocator);
                    }
                    const key_copy = try allocator.dupe(u8, key);
                    errdefer allocator.free(key_copy);
                    try obj.put(allocator, key_copy, inner);
                    owned_val = .{ .object = obj };
                },
                .index => {
                    const arr = try allocator.alloc(JsonValue, 1);
                    arr[0] = inner;
                    owned_val = .{ .array = arr };
                },
            }
        } else {
            break;
        }
    }

    if (parent == null) {
        if (owned_val == null) return error.CannotDeleteInEmptyDocument;
        const content = try main.stringifyJsonValue(allocator, owned_val.?);
        defer allocator.free(content);
        const edit = Edit{
            .offset = if (root) |r| r.offset else 0,
            .length = if (root) |r| r.length else 0,
            .content = content,
        };
        return withFormatting(allocator, text, edit, options);
    }

    const parent_node = parent.?;
    if (parent_node.type == .object and last_segment != null and last_segment.? == .property and parent_node.children != null) {
        const key = last_segment.?.property;
        const children = parent_node.children.?;
        const existing = parser_mod.findNodeAtLocation(parent_node, &.{.{ .property = key }});
        if (existing) |existing_node| {
            if (owned_val == null) {
                const existing_parent = existing_node.parent orelse return error.MalformedAst;
                const property_index = std.mem.indexOfScalar(*Node, children, existing_parent) orelse return error.MalformedAst;
                var remove_begin: usize = undefined;
                var remove_end: usize = existing_parent.offset + existing_parent.length;
                if (property_index > 0) {
                    const previous = children[property_index - 1];
                    remove_begin = previous.offset + previous.length;
                } else {
                    remove_begin = parent_node.offset + 1;
                    if (children.len > 1) {
                        const next = children[1];
                        remove_end = next.offset;
                    }
                }
                return withFormatting(allocator, text, .{
                    .offset = remove_begin,
                    .length = remove_end - remove_begin,
                    .content = "",
                }, options);
            } else {
                const content = try main.stringifyJsonValue(allocator, owned_val.?);
                defer allocator.free(content);
                return withFormatting(allocator, text, .{
                    .offset = existing_node.offset,
                    .length = existing_node.length,
                    .content = content,
                }, options);
            }
        } else {
            if (owned_val == null) return try allocator.alloc(Edit, 0);
            const key_json = try main.stringifyJsonValue(allocator, .{ .string = key });
            defer allocator.free(key_json);
            const val_json = try main.stringifyJsonValue(allocator, owned_val.?);
            defer allocator.free(val_json);
            const new_property = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ key_json, val_json });
            defer allocator.free(new_property);

            const index: usize = if (options.get_insertion_index) |cb| blk: {
                var prop_names = try allocator.alloc([]const u8, children.len);
                defer allocator.free(prop_names);
                for (children, 0..) |p, i| {
                    prop_names[i] = if (p.children) |pc|
                        (if (pc.len > 0 and pc[0].value != null and pc[0].value.? == .string) pc[0].value.?.string else "")
                    else
                        "";
                }
                break :blk cb(options.get_insertion_index_context, prop_names);
            } else children.len;

            var edit_content: []u8 = undefined;
            var offset: usize = undefined;
            if (index > 0) {
                const previous = children[index - 1];
                offset = previous.offset + previous.length;
                edit_content = try std.fmt.allocPrint(allocator, ",{s}", .{new_property});
            } else if (children.len == 0) {
                offset = parent_node.offset + 1;
                edit_content = try allocator.dupe(u8, new_property);
            } else {
                offset = parent_node.offset + 1;
                edit_content = try std.fmt.allocPrint(allocator, "{s},", .{new_property});
            }
            defer allocator.free(edit_content);
            return withFormatting(allocator, text, .{ .offset = offset, .length = 0, .content = edit_content }, options);
        }
    } else if (parent_node.type == .array and last_segment != null and last_segment.? == .index and parent_node.children != null) {
        const insert_index = last_segment.?.index;
        const children = parent_node.children.?;
        if (insert_index == -1) {
            if (owned_val == null) return error.InvalidArrayIndex;
            const new_property = try main.stringifyJsonValue(allocator, owned_val.?);
            defer allocator.free(new_property);
            var offset: usize = undefined;
            var edit_content: []u8 = undefined;
            if (children.len == 0) {
                offset = parent_node.offset + 1;
                edit_content = try allocator.dupe(u8, new_property);
            } else {
                const previous = children[children.len - 1];
                offset = previous.offset + previous.length;
                edit_content = try std.fmt.allocPrint(allocator, ",{s}", .{new_property});
            }
            defer allocator.free(edit_content);
            return withFormatting(allocator, text, .{ .offset = offset, .length = 0, .content = edit_content }, options);
        } else if (owned_val == null and insert_index >= 0 and @as(usize, @intCast(insert_index)) < children.len) {
            const removal_index: usize = @intCast(insert_index);
            const to_remove = children[removal_index];
            var edit: Edit = undefined;
            if (children.len == 1) {
                edit = .{ .offset = parent_node.offset + 1, .length = parent_node.length - 2, .content = "" };
            } else if (children.len - 1 == removal_index) {
                const previous = children[removal_index - 1];
                const offset = previous.offset + previous.length;
                const parent_end_offset = parent_node.offset + parent_node.length;
                edit = .{ .offset = offset, .length = parent_end_offset - 2 - offset, .content = "" };
            } else {
                edit = .{ .offset = to_remove.offset, .length = children[removal_index + 1].offset - to_remove.offset, .content = "" };
            }
            return withFormatting(allocator, text, edit, options);
        } else if (owned_val != null and insert_index >= 0) {
            const uidx: usize = @intCast(insert_index);
            const new_property = try main.stringifyJsonValue(allocator, owned_val.?);
            defer allocator.free(new_property);
            var offset: usize = undefined;
            var length: usize = 0;
            var edit_content: []u8 = undefined;
            if (!options.is_array_insertion and children.len > uidx) {
                const to_modify = children[uidx];
                offset = to_modify.offset;
                length = to_modify.length;
                edit_content = try allocator.dupe(u8, new_property);
            } else if (children.len == 0 or uidx == 0) {
                offset = parent_node.offset + 1;
                edit_content = if (children.len == 0)
                    try allocator.dupe(u8, new_property)
                else
                    try std.fmt.allocPrint(allocator, "{s},", .{new_property});
            } else {
                const index = if (uidx > children.len) children.len else uidx;
                const previous = children[index - 1];
                offset = previous.offset + previous.length;
                edit_content = try std.fmt.allocPrint(allocator, ",{s}", .{new_property});
            }
            defer allocator.free(edit_content);
            return withFormatting(allocator, text, .{ .offset = offset, .length = length, .content = edit_content }, options);
        } else {
            return error.InvalidArrayIndex;
        }
    } else {
        return error.InvalidParentType;
    }
}

fn withFormatting(allocator: Allocator, text: []const u8, edit: Edit, options: ModificationOptions) EditError![]Edit {
    const fmt_opts_in = options.formatting_options orelse {
        const res = try allocator.alloc(Edit, 1);
        errdefer allocator.free(res);
        res[0] = .{
            .offset = edit.offset,
            .length = edit.length,
            .content = try allocator.dupe(u8, edit.content),
        };
        return res;
    };

    var new_text = try applyEdit(allocator, text, edit);
    defer allocator.free(new_text);

    var begin = edit.offset;
    var end = edit.offset + edit.content.len;
    if (edit.length == 0 or edit.content.len == 0) {
        while (begin > 0 and !format_mod.isEOL(new_text, begin - 1)) {
            begin -= 1;
        }
        while (end < new_text.len and !format_mod.isEOL(new_text, end)) {
            end += 1;
        }
    }

    var fmt_opts = fmt_opts_in;
    fmt_opts.keep_lines = false;
    const edits = try format_mod.format(allocator, new_text, .{ .offset = begin, .length = end - begin }, fmt_opts);
    defer main.freeEdits(allocator, edits);

    var i = edits.len;
    while (i > 0) {
        i -= 1;
        const e = edits[i];
        const next_text = try applyEdit(allocator, new_text, e);
        allocator.free(new_text);
        new_text = next_text;
        begin = @min(begin, e.offset);
        end = @max(end, e.offset + e.length);
        end = @intCast(@as(isize, @intCast(end)) + @as(isize, @intCast(e.content.len)) - @as(isize, @intCast(e.length)));
    }

    const edit_length = text.len - (new_text.len - end) - begin;
    const res = try allocator.alloc(Edit, 1);
    errdefer allocator.free(res);
    res[0] = .{
        .offset = begin,
        .length = edit_length,
        .content = try allocator.dupe(u8, new_text[begin..end]),
    };
    return res;
}

pub fn applyEdit(allocator: Allocator, text: []const u8, edit: Edit) ![]u8 {
    const out = try allocator.alloc(u8, text.len - edit.length + edit.content.len);
    @memcpy(out[0..edit.offset], text[0..edit.offset]);
    @memcpy(out[edit.offset .. edit.offset + edit.content.len], edit.content);
    @memcpy(out[edit.offset + edit.content.len ..], text[edit.offset + edit.length ..]);
    return out;
}

pub fn isWS(text: []const u8, offset: usize) bool {
    if (offset >= text.len) return false;
    return switch (text[offset]) {
        '\r', '\n', ' ', '\t' => true,
        else => false,
    };
}
