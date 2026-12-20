// Port of `extensions/markdown-language-features/src/util/uriList.ts`.
//
// The entries borrow their strings from the arena passed to `from`; the
// `UriList` itself carries no allocator and needs no deinit, matching the
// immutable upstream value.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("uri.zig");
const URI = uri_mod.URI;

pub const Entry = struct {
    uri: URI,
    str: []const u8,
};

pub const UriList = struct {
    entries: []const Entry,

    pub fn from(arena: Allocator, str: []const u8) !UriList {
        var entries: std.ArrayList(Entry) = .empty;
        errdefer entries.deinit(arena);
        var lines = std.mem.splitSequence(u8, str, "\r\n");
        while (lines.next()) |raw_line| {
            if (std.mem.startsWith(u8, raw_line, "#")) continue;
            const line = std.mem.trim(u8, raw_line, " \t\r\n");
            const uri = uri_mod.parse(arena, line) catch continue;
            try entries.append(arena, .{ .uri = uri, .str = try arena.dupe(u8, line) });
        }
        return .{ .entries = try entries.toOwnedSlice(arena) };
    }
};

const testing = std.testing;

test "uri list: comments, trimming and CRLF split" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try UriList.from(arena, "# comment\r\n  https://example.com/a  \r\n");
    // The trailing CRLF produces one empty line; `Uri.parse("")` succeeds as a
    // `file:` URI, so upstream keeps it as an entry too.
    try testing.expectEqual(@as(usize, 2), list.entries.len);
    try testing.expectEqualStrings("https://example.com/a", list.entries[0].str);
    try testing.expectEqualStrings("https", list.entries[0].uri.scheme);
}
