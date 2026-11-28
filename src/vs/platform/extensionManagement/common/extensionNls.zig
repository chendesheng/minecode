// Port of src/vs/platform/extensionManagement/common/extensionNls.ts.
// Localize the in-memory manifest, not the installed VSIX or its signature.
// The default NLS file is supported; language-pack selection is separate.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn localizeManifest(a: Allocator, manifest: *Value, translations: Value, fallback: ?Value) !void {
    try visit(a, manifest, translations, fallback, false, null);
}

fn message(translations: Value, key: []const u8) ?[]const u8 {
    if (translations != .object) return null;
    const value = translations.object.get(key) orelse return null;
    return switch (value) {
        .string => value.string,
        .object => if (value.object.get("message")) |entry| if (entry == .string) entry.string else null else null,
        else => null,
    };
}

fn visit(a: Allocator, value: *Value, translations: Value, fallback: ?Value, command: bool, key: ?[]const u8) !void {
    switch (value.*) {
        .string => |text| {
            if (text.len < 2 or text[0] != '%' or text[text.len - 1] != '%') return;
            const nls_key = text[1 .. text.len - 1];
            const original = if (fallback) |source| message(source, nls_key) else null;
            const localized = message(translations, nls_key) orelse original orelse return;
            if (localized.len == 0) return;
            if (command and key != null and (std.mem.eql(u8, key.?, "title") or std.mem.eql(u8, key.?, "category")) and original != null and original.?.len > 0 and !std.mem.eql(u8, original.?, localized)) {
                var translated: std.json.ObjectMap = .empty;
                try translated.put(a, "value", .{ .string = try a.dupe(u8, localized) });
                try translated.put(a, "original", .{ .string = try a.dupe(u8, original.?) });
                value.* = .{ .object = translated };
            } else value.* = .{ .string = try a.dupe(u8, localized) };
        },
        .object => |*object| {
            for (object.keys(), object.values()) |member, *entry| {
                try visit(a, entry, translations, fallback, command or std.mem.eql(u8, member, "commands"), member);
            }
        },
        .array => |*array| {
            for (array.items) |*entry| try visit(a, entry, translations, fallback, command, null);
        },
        else => {},
    }
}

/// Read the installed extension's default message bundle. Missing and
/// malformed bundles leave the manifest usable, as in the upstream scanner.
pub fn localizeDefaultManifest(a: Allocator, io: std.Io, extension_path: []const u8, manifest: *Value) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = try std.fs.path.join(scratch, &.{ extension_path, "package.nls.json" });
    const contents = std.Io.Dir.cwd().readFileAlloc(io, path, scratch, .unlimited) catch return;
    const translations = std.json.parseFromSliceLeaky(Value, scratch, contents, .{}) catch return;
    if (translations != .object) return;
    try localizeManifest(a, manifest, translations, null);
}
