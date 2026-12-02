// Port of the catalog contract of `src/vs/base/common/codicons.ts` and
// `src/vs/base/common/codiconsLibrary.ts`.
//
// The Zig catalogs are generated from the pinned checkout by
// `scripts/gen-codicons.py`; these cases pin the generated table's shape and
// the upstream aliasing/derivation rules.

const std = @import("std");
const codicons = @import("../../common/codicons.zig");
const library = @import("../../common/codiconsLibrary.zig");
const util = @import("../../common/codiconsUtil.zig");

test "catalog counts match the pinned upstream files" {
    try std.testing.expectEqual(@as(usize, 764), library.entries.len);
    try std.testing.expectEqual(@as(usize, 32), codicons.derived_entries.len);
    // `getCodiconFontCharacters` is one map keyed by icon ID, so derived IDs
    // replace same-ID library entries.
    try std.testing.expectEqual(@as(usize, 789), codicons.getCodiconFontCharacters().len);
    // The Codicon namespace follows object-spread rules: same-named derived
    // values replace the library value.
    try std.testing.expectEqual(@as(usize, 793), codicons.getAllCodicons().len);
}

test "named values keep the upstream ID and character" {
    try std.testing.expectEqualStrings("lightbulb", codicons.Codicon.lightbulb.id);
    try std.testing.expectEqualStrings("light-bulb", codicons.Codicon.lightBulb.id);
    try std.testing.expectEqual(@as(u21, 0xea61), codiconCharacter("lightbulb").?);
    try std.testing.expectEqual(@as(u21, 0xea61), codiconCharacter("light-bulb").?);

    // Aliases share one character under distinct IDs.
    try std.testing.expectEqual(@as(u21, 0xea60), codiconCharacter("add").?);
    try std.testing.expectEqual(@as(u21, 0xea60), codiconCharacter("plus").?);
    try std.testing.expectEqual(@as(u21, 0xea6a), codiconCharacter("star").?);
    try std.testing.expectEqual(@as(u21, 0xea6a), codiconCharacter("star-empty").?);
}

test "derived codicons acquire the referenced character" {
    try std.testing.expectEqualStrings("dialog-error", codicons.Codicon.dialogError.id);
    try std.testing.expectEqual(@as(u21, 0xea87), codiconCharacter("dialog-error").?);
    try std.testing.expectEqual(@as(u21, 0xea87), codiconCharacter("error").?);

    try std.testing.expectEqual(0xea9b, codiconCharacter("quick-input-back").?);
    try std.testing.expectEqual(0xea74, codiconCharacter("dialog-info").?);
}

test "derived font character overrides the library entry" {
    // `codicons.ts` re-registers `git-fetch` (0xec1d) after the library's
    // 0xecb2 entry; the font-character table keeps the later value.
    try std.testing.expectEqual(@as(u21, 0xec1d), codiconCharacter("git-fetch").?);
}

test "every catalog entry has matching UTF-8 text" {
    for (codicons.getCodiconFontCharacters()) |entry| {
        var view = std.unicode.Utf8View.init(entry.text) catch return error.InvalidCatalog;
        var iterator = view.iterator();
        try std.testing.expectEqual(entry.character, iterator.nextCodepoint().?);
        try std.testing.expectEqual(@as(?u21, null), iterator.nextCodepoint());
    }
}

fn codiconCharacter(id: []const u8) ?u21 {
    for (codicons.getCodiconFontCharacters()) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry.character;
    }
    return null;
}

test "register is a pure constructor" {
    const value = util.register("add", 0xea60);
    try std.testing.expectEqualStrings("add", value.id);
}
