// Port of the `EXTENSION_CATEGORIES` constant from
// `src/vs/platform/extensions/common/extensions.ts`.
//
// Only the category list is ported so far; the extension identifier,
// manifest and type contracts from the same module are still inline in the
// scanner and extension-management ports.
const std = @import("std");

pub const EXTENSION_CATEGORIES = [_][]const u8{
    "AI",
    "Azure",
    "Chat",
    "Data Science",
    "Debuggers",
    "Extension Packs",
    "Education",
    "Formatters",
    "Keymaps",
    "Language Packs",
    "Linters",
    "Machine Learning",
    "Notebooks",
    "Programming Languages",
    "SCM Providers",
    "Snippets",
    "Testing",
    "Themes",
    "Visualization",
    "Other",
};

test "extensions: EXTENSION_CATEGORIES matches the upstream list" {
    // The list is user-visible through `--list-extensions --category`; keep
    // the count and a few representative entries pinned to upstream.
    try std.testing.expectEqual(@as(usize, 20), EXTENSION_CATEGORIES.len);
    try std.testing.expectEqualStrings("AI", EXTENSION_CATEGORIES[0]);
    try std.testing.expectEqualStrings("Data Science", EXTENSION_CATEGORIES[3]);
    try std.testing.expectEqualStrings("Programming Languages", EXTENSION_CATEGORIES[13]);
    try std.testing.expectEqualStrings("Other", EXTENSION_CATEGORIES[19]);
}
