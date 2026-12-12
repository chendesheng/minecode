// Port of `vscode-markdown-languageservice/src/test/path.test.ts`.
//
// Native adaptation: positions and ranges are the service's zero-based
// UTF-8 values instead of LSP types.

const std = @import("std");
const testing = std.testing;
const path = @import("../util/path.zig");
const config_mod = @import("../config.zig");
const Range = @import("../types/range.zig").Range;

test "parseLocationInfoFromFragment: Should not parse empty fragment" {
    try testing.expect(path.parseLocationInfoFromFragment("") == null);
}

test "parseLocationInfoFromFragment: Should not parse non-location fragment" {
    try testing.expect(path.parseLocationInfoFromFragment("some-header") == null);
}

test "parseLocationInfoFromFragment: Should parse line number without L prefix" {
    const result = path.parseLocationInfoFromFragment("73");
    try testing.expectEqual(Range.create(72, 0, 72, 0), result.?);
}

test "parseLocationInfoFromFragment: Should parse line number with L prefix" {
    const result = path.parseLocationInfoFromFragment("L73");
    try testing.expectEqual(Range.create(72, 0, 72, 0), result.?);
}

test "parseLocationInfoFromFragment: Should parse line and column without L prefix" {
    const result = path.parseLocationInfoFromFragment("73,84");
    try testing.expectEqual(Range.create(72, 83, 72, 83), result.?);
}

test "parseLocationInfoFromFragment: Should parse line and column with L prefix" {
    const result = path.parseLocationInfoFromFragment("L73,84");
    try testing.expectEqual(Range.create(72, 83, 72, 83), result.?);
}

test "parseLocationInfoFromFragment: Should parse line range without L prefix" {
    const result = path.parseLocationInfoFromFragment("73-83");
    try testing.expectEqual(Range.create(72, 0, 82, 0), result.?);
}

test "parseLocationInfoFromFragment: Should parse line range with L prefix" {
    const result = path.parseLocationInfoFromFragment("L73-L83");
    try testing.expectEqual(Range.create(72, 0, 82, 0), result.?);
}

test "parseLocationInfoFromFragment: Should parse full range without L prefix" {
    const result = path.parseLocationInfoFromFragment("73,84-83,52");
    try testing.expectEqual(Range.create(72, 83, 82, 51), result.?);
}

test "parseLocationInfoFromFragment: Should parse full range with L prefix" {
    const result = path.parseLocationInfoFromFragment("L73,84-L83,52");
    try testing.expectEqual(Range.create(72, 83, 82, 51), result.?);
}

test "parseLocationInfoFromFragment: Should be case insensitive for L prefix" {
    const result = path.parseLocationInfoFromFragment("l73");
    try testing.expectEqual(Range.create(72, 0, 72, 0), result.?);
}

test "path: looksLikeMarkdownFilePath follows path.extname dotfile rules" {
    const config = config_mod.LsConfiguration{};
    try testing.expect(path.looksLikeMarkdownFilePath(&config, "readme.md"));
    try testing.expect(path.looksLikeMarkdownFilePath(&config, "sub/README.MD"));
    try testing.expect(!path.looksLikeMarkdownFilePath(&config, ".md"));
    try testing.expect(!path.looksLikeMarkdownFilePath(&config, "readme.txt"));
}
