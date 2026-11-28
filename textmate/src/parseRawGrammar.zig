// Port of `vscode-textmate/src/parseRawGrammar.ts`
// (microsoft/vscode-textmate v9.3.2).
const std = @import("std");
const rawGrammar = @import("rawGrammar.zig");
const json = @import("json.zig");
const plist = @import("plist.zig");
const debug = @import("debug.zig");
const Allocator = std.mem.Allocator;

/// Parse a `.json` grammar with the JSON reader, otherwise as a plist. The
/// returned grammar owns its arena and must be deinitialized by the caller.
pub fn parseRawGrammar(allocator: Allocator, content: []const u8, file_path: ?[]const u8) !rawGrammar.RawGrammar {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();

    const value = if (file_path) |borrowed_path| blk: {
        // Location metadata is retained by nested grammar objects and may
        // be cloned long after the caller releases the extension catalog.
        // JavaScript strings have GC lifetime; the Zig grammar owns its copy.
        const path = try scratch.dupe(u8, borrowed_path);
        if (std.mem.endsWith(u8, path, ".json")) {
            break :blk try json.parseJSON(scratch, content, path, debug.DebugFlags.in_debug_mode);
        }
        break :blk try plist.parseWithLocation(
            scratch,
            content,
            path,
            if (debug.DebugFlags.in_debug_mode) "$vscodeTextmateLocation" else null,
        );
    } else try plist.parseWithLocation(
        scratch,
        content,
        null,
        if (debug.DebugFlags.in_debug_mode) "$vscodeTextmateLocation" else null,
    );

    const root = switch (value) {
        .object => |object| object,
        else => return error.InvalidGrammar,
    };

    return .{ .arena = arena, .root = root };
}

test "raw grammar owns the metadata filename beyond the caller's catalog" {
    const a = std.testing.allocator;
    const path = try a.dupe(u8, "fixture.tmLanguage");
    defer a.free(path);
    var grammar = try parseRawGrammar(a,
        \\<plist><dict><key>scopeName</key><string>source.fixture</string>
        \\<key>repository</key><dict><key>nested</key><dict>
        \\<key>match</key><string>fixture</string></dict></dict></dict></plist>
    , path);
    defer grammar.deinit();
    // Mutating the caller's buffer makes the regression deterministic rather
    // than relying on whether freed memory has been unmapped/reused.
    @memset(path, 'x');
    const nested = grammar.root.getObject("repository").?.getObject("nested").?;
    try std.testing.expectEqualStrings("fixture.tmLanguage", nested.location.?.filename.?);
    var copy = try grammar.clone(a);
    defer copy.deinit();
    try std.testing.expectEqualStrings("fixture.tmLanguage", copy.root.getObject("repository").?.getObject("nested").?.location.?.filename.?);
}
