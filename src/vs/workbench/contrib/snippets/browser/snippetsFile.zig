// Port of the snippet file parser in src/vs/workbench/contrib/snippets/browser/snippetsFile.ts.
// Prefix variants become native completion items when a file is loaded.
const std = @import("std");
const Allocator = std.mem.Allocator;
const completion = @import("../../../../editor/common/languages/completion.zig");
fn joinedText(arena: Allocator, value: std.json.Value) !?[]const u8 {
    if (value == .string) return value.string;
    if (value != .array) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |part| {
        if (part != .string) return null;
        try parts.append(arena, part.string);
    }
    return try std.mem.join(arena, "\n", parts.items);
}

pub fn addSnippet(arena: Allocator, items: *std.ArrayList(completion.CompletionItem), name: []const u8, value: std.json.Value) !void {
    if (value != .object) return;
    const body = try joinedText(arena, value.object.get("body") orelse return) orelse return;
    const description = try joinedText(arena, value.object.get("description") orelse .null);
    const prefix = value.object.get("prefix") orelse return;
    const prefixes: []const std.json.Value = if (prefix == .array) prefix.array.items else &.{prefix};
    for (prefixes) |p| {
        if (p != .string or p.string.len == 0) continue;
        try items.append(arena, .{
            .label = p.string,
            .kind = .Snippet,
            .structured_label = true,
            .label_description = name,
            .detail = description orelse name,
            .insert_text = body,
            .insert_text_rules = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet),
            .sort_text = try std.fmt.allocPrint(arena, "z-{s}", .{p.string}),
        });
    }
}
