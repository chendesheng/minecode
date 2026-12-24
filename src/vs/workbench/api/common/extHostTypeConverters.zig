// Port of the document-selector DTO conversion used by
// src/vs/workbench/api/common/extHostTypeConverters.ts.
// The received strings are owned by the supplied arena.
const std = @import("std");
const Allocator = std.mem.Allocator;
const selector_mod = @import("../../../editor/common/languageSelector.zig");
const std_uri = @import("../../../base/common/stdUri.zig");

pub fn parseSelector(arena: Allocator, value: std.json.Value) !selector_mod.Selector {
    switch (value) {
        .string => |language| return .{ .language = try arena.dupe(u8, language) },
        .array => |array| {
            const items = try arena.alloc(selector_mod.Selector, array.items.len);
            for (array.items, 0..) |item, index| items[index] = try parseSelector(arena, item);
            return .{ .list = items };
        },
        .object => |object| {
            var filter: selector_mod.Filter = .{};
            if (object.get("language")) |language| if (language == .string) {
                filter.language = try arena.dupe(u8, language.string);
            };
            if (object.get("scheme")) |scheme| if (scheme == .string) {
                filter.scheme = try arena.dupe(u8, scheme.string);
            };
            if (object.get("notebookType")) |notebook| if (notebook == .string) {
                filter.notebook_type = try arena.dupe(u8, notebook.string);
            };
            if (object.get("exclusive")) |exclusive| filter.exclusive = exclusive == .bool and exclusive.bool;
            if (object.get("isBuiltin")) |builtin| filter.is_builtin = builtin == .bool and builtin.bool;
            if (object.get("pattern")) |pattern_value| {
                if (pattern_value == .string) {
                    filter.pattern = .{ .string = try arena.dupe(u8, pattern_value.string) };
                } else if (pattern_value == .object) {
                    const pattern_object = pattern_value.object;
                    const text = if (pattern_object.get("pattern")) |pattern_text| if (pattern_text == .string) pattern_text.string else "" else "";
                    // IRelativePatternDto carries `base` as the extension
                    // host's native fsPath. Prefer it over UriComponents.path:
                    // on Windows the URI path uses `/C:/...` while selector
                    // candidates use `C:\...`.
                    var base: []const u8 = "";
                    if (pattern_object.get("base")) |base_json| {
                        if (base_json == .string) base = try arena.dupe(u8, base_json.string);
                    } else if (pattern_object.get("baseUri")) |base_json| {
                        const components = try std_uri.componentsFromJson(base_json, arena);
                        const base_uri: std.Uri = .{
                            .scheme = components.scheme,
                            .user = null,
                            .password = null,
                            .host = if (components.authority.len > 0) .{ .raw = components.authority } else null,
                            .port = null,
                            .path = .{ .raw = components.path },
                            .query = if (components.query.len > 0) .{ .raw = components.query } else null,
                            .fragment = if (components.fragment.len > 0) .{ .raw = components.fragment } else null,
                        };
                        base = try arena.dupe(u8, try std_uri.fsPath(base_uri, arena));
                    }
                    filter.pattern = .{ .relative = .{ .base = base, .pattern = try arena.dupe(u8, text) } };
                }
            }
            return .{ .filter = filter };
        },
        else => return .{ .language = "" },
    }
}

test "extHostTypeConverters: relative pattern selector uses the DTO native base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"pattern":{"base":"C:\\Users\\me\\project","baseUri":{"$mid":1,"scheme":"file","authority":"","path":"/c:/Users/me/project","query":"","fragment":""},"pattern":"*.ts"}}
    , .{});
    const parsed = try parseSelector(a, value);
    const candidate = selector_mod.Candidate{
        .scheme = "file",
        .fs_path = "C:\\Users\\me\\project\\a.ts",
        .language = "typescript",
        .synchronized = true,
    };
    try std.testing.expectEqual(@as(i32, 10), try selector_mod.score(a, parsed, candidate));
}
