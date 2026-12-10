// Port of the JSONC text-edit portion of
// `src/vs/base/common/jsonEdit.ts` used by
// `src/vs/workbench/services/configuration/common/configurationEditing.ts`.
//
// The browser implementation edits a Monaco text model; the terminal edits the
// settings file text with the vendored `jsonc-parser` `setProperty` /
// `removeProperty` and `applyEdits` primitives. Comments, key order and the
// file's indentation/EOL style are preserved because the edit is applied to the
// original bytes instead of re-serializing a parsed tree.
const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../language/common/jsonLanguageService/jsonc-parser/src/main.zig");
const parser = jsonc.parser;

pub const Value = std.json.Value;

pub const EditError = error{InvalidConfiguration} || jsonc.EditError || Allocator.Error;

/// Terminal adaptation for nullable settings. In the browser editor a `null`
/// value is written as JSON `null` and `undefined` removes the property; this
/// port's optional value conflates the two. `null_is_value` keeps the literal
/// null (used by `workbench.iconTheme: null`), the default removes it.
pub const WriteOptions = struct {
    null_is_value: bool = false,
};

/// Returns the text with `path` set to `value`, or with the property removed
/// when `value` is null. The caller owns the returned slice.
///
/// The path must use one segment per JSON property, in the order the settings
/// file nests them: `{"editor.tabSize"}` is `["editor.tabSize"]`, a language
/// block is `["[typescript]", "editor.tabSize"]` and a `.code-workspace`
/// settings entry is `["settings", "editor.tabSize"]`.
pub fn writeText(
    allocator: Allocator,
    text: []const u8,
    path: []const []const u8,
    value: ?Value,
) EditError![]u8 {
    return writeTextWithOptions(allocator, text, path, value, .{});
}

pub fn writeTextWithOptions(
    allocator: Allocator,
    text: []const u8,
    path: []const []const u8,
    value: ?Value,
    write_options: WriteOptions,
) EditError![]u8 {
    var errors: std.ArrayListUnmanaged(jsonc.ParseError) = .empty;
    defer errors.deinit(allocator);
    var parsed = parser.parse(allocator, text, &errors, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidConfiguration;
    defer if (parsed) |*json_value| json_value.deinit(allocator);
    if (errors.items.len > 0 or parsed == null) return error.InvalidConfiguration;
    switch (parsed.?) {
        .object => {},
        else => return error.InvalidConfiguration,
    }

    if (path.len == 0) return error.InvalidConfiguration;
    const segments = try allocator.alloc(jsonc.Segment, path.len);
    defer allocator.free(segments);
    for (path, segments) |key, *segment| segment.* = .{ .property = key };
    const options = jsonc.ModificationOptions{ .formatting_options = detectFormatting(text) };

    if (value == null or (value.? == .null and !write_options.null_is_value)) {
        const edits = try jsonc.edit.removeProperty(allocator, text, segments, options);
        defer jsonc.freeEdits(allocator, edits);
        if (edits.len == 0) return allocator.dupe(u8, text);
        return jsonc.applyEdits(allocator, text, edits);
    }

    var json_value = try toJsonValue(allocator, value.?);
    defer json_value.deinit(allocator);
    const edits = try jsonc.modify(allocator, text, segments, json_value, options);
    defer jsonc.freeEdits(allocator, edits);
    if (edits.len == 0) return allocator.dupe(u8, text);
    return jsonc.applyEdits(allocator, text, edits);
}

/// Detects the file's indentation and line ending so a new property matches the
/// surrounding document, like `jsonc-parser`'s formatting options derived from
/// the Monaco model.
pub fn detectFormatting(text: []const u8) jsonc.FormattingOptions {
    var insert_spaces = true;
    var tab_size: usize = 4;
    var detected = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (line[0] == '\t') {
            insert_spaces = false;
            detected = true;
            break;
        }
        if (line[0] != ' ') continue;
        var spaces: usize = 0;
        while (spaces < line.len and line[spaces] == ' ') : (spaces += 1) {}
        // Only indented values count; a line at column zero cannot tell us the
        // indentation width.
        if (spaces < line.len and line[spaces] != '}') {
            tab_size = spaces;
            detected = true;
            break;
        }
    }
    if (!detected) {
        insert_spaces = true;
        tab_size = 4;
    }
    const eol = if (std.mem.indexOf(u8, text, "\r\n") != null) "\r\n" else "\n";
    return .{
        .tab_size = tab_size,
        .insert_spaces = insert_spaces,
        .eol = eol,
        .insert_final_newline = std.mem.endsWith(u8, text, eol),
    };
}

fn toJsonValue(allocator: Allocator, value: Value) Allocator.Error!jsonc.JsonValue {
    return switch (value) {
        .null => .null,
        .bool => |inner| .{ .bool = inner },
        .integer => |inner| .{ .number = @floatFromInt(inner) },
        .float => |inner| .{ .number = inner },
        .number_string => |inner| .{ .number = std.fmt.parseFloat(f64, inner) catch 0 },
        .string => |inner| .{ .string = try allocator.dupe(u8, inner) },
        .array => |array| blk: {
            const items = try allocator.alloc(jsonc.JsonValue, array.items.len);
            var built: usize = 0;
            errdefer {
                for (items[0..built]) |*item| item.deinit(allocator);
                allocator.free(items);
            }
            for (array.items, 0..) |item, index| {
                items[index] = try toJsonValue(allocator, item);
                built = index + 1;
            }
            break :blk .{ .array = items };
        },
        .object => |object| blk: {
            var map: std.StringArrayHashMapUnmanaged(jsonc.JsonValue) = .empty;
            errdefer {
                var iterator = map.iterator();
                while (iterator.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                map.deinit(allocator);
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                var item = try toJsonValue(allocator, entry.value_ptr.*);
                errdefer item.deinit(allocator);
                try map.put(allocator, key, item);
            }
            break :blk .{ .object = map };
        },
    };
}

test "jsonEditing: inserting a setting preserves comments and indentation" {
    const allocator = std.testing.allocator;
    const text =
        \\{
        \\    // Keep this comment.
        \\    "editor.tabSize": 4,
        \\    "editor.insertSpaces": true
        \\}
        \\
    ;
    const updated = try writeText(allocator, text, &.{"editor.fontSize"}, .{ .integer = 14 });
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "// Keep this comment.") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"editor.tabSize\": 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"editor.fontSize\": 14") != null);
}

test "jsonEditing: replacing a setting keeps the rest of the file byte-identical" {
    const allocator = std.testing.allocator;
    const text =
        \\{
        \\  // comment
        \\  "editor.tabSize": 4,
        \\  "files.eol": "\n"
        \\}
        \\
    ;
    const updated = try writeText(allocator, text, &.{"editor.tabSize"}, .{ .integer = 2 });
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"editor.tabSize\": 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "// comment") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"files.eol\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"editor.tabSize\": 4") == null);
}

test "jsonEditing: a null value removes the property and keeps comments" {
    const allocator = std.testing.allocator;
    const text =
        \\{
        \\  // before
        \\  "editor.tabSize": 4,
        \\  "editor.fontSize": 12
        \\}
        \\
    ;
    const updated = try writeText(allocator, text, &.{"editor.fontSize"}, null);
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "// before") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "editor.fontSize") == null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"editor.tabSize\": 4") != null);
}

test "jsonEditing: null_is_value writes an explicit JSON null" {
    const allocator = std.testing.allocator;
    const text =
        \\{
        \\  "workbench.colorTheme": "Dark 2026"
        \\}
        \\
    ;
    const updated = try writeTextWithOptions(allocator, text, &.{"workbench.iconTheme"}, .null, .{ .null_is_value = true });
    defer allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"workbench.iconTheme\": null") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"workbench.colorTheme\": \"Dark 2026\"") != null);

    // The same write through the default path removes an existing property.
    const with_null =
        \\{
        \\  "workbench.iconTheme": null
        \\}
        \\
    ;
    const removed = try writeTextWithOptions(allocator, with_null, &.{"workbench.iconTheme"}, .null, .{});
    defer allocator.free(removed);
    try std.testing.expect(std.mem.indexOf(u8, removed, "workbench.iconTheme") == null);
}

test "jsonEditing: language block and workspace settings paths" {
    const allocator = std.testing.allocator;
    const language = try writeText(
        allocator,
        "{\n    \"editor.tabSize\": 4\n}\n",
        &.{ "[typescript]", "editor.tabSize" },
        .{ .integer = 2 },
    );
    defer allocator.free(language);
    try std.testing.expect(std.mem.indexOf(u8, language, "\"[typescript]\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, language, "\"editor.tabSize\": 2") != null);

    const workspace = try writeText(
        allocator,
        "{\n    \"settings\": {\n        \"editor.tabSize\": 4\n    }\n}\n",
        &.{ "settings", "editor.fontSize" },
        .{ .integer = 14 },
    );
    defer allocator.free(workspace);
    try std.testing.expect(std.mem.indexOf(u8, workspace, "\"editor.fontSize\": 14") != null);
}

test "jsonEditing: invalid JSON is rejected before editing" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidConfiguration, writeText(allocator, "{ \"bad\": ", &.{"editor.tabSize"}, .{ .integer = 2 }));
}

test "jsonEditing: detects indentation and line endings" {
    try std.testing.expectEqual(@as(?usize, 2), detectFormatting("{\n  \"a\": 1\n}\n").tab_size);
    try std.testing.expectEqual(@as(bool, true), detectFormatting("{\n  \"a\": 1\n}\n").insert_spaces);
    try std.testing.expectEqual(@as(bool, false), detectFormatting("{\n\t\"a\": 1\n}\n").insert_spaces);
    try std.testing.expectEqualStrings("\r\n", detectFormatting("{\r\n    \"a\": 1\r\n}\r\n").eol.?);
}
