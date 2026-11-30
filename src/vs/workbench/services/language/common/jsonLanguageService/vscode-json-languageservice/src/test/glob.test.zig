// Port of `vscode-json-languageservice/src/test/glob.test.ts`.

const std = @import("std");
const glob = @import("../utils/glob.zig");

fn matchGlob(pattern: []const u8, input: []const u8, opts: glob.GlobOptions) bool {
    const re = glob.createRegex(std.testing.allocator, pattern, opts) orelse return false;
    defer re.deinit();
    return re.testMatch(input);
}

test "json-languageservice glob: basic wildcards" {
    try std.testing.expect(matchGlob("*", "foo", .{}));
    try std.testing.expect(matchGlob("*", "foo/bar", .{}));
    try std.testing.expect(matchGlob("f*", "foo", .{}));
    try std.testing.expect(!matchGlob("f*", "bar", .{}));
    try std.testing.expect(matchGlob("*o", "foo", .{}));
    try std.testing.expect(matchGlob("*.json", "package.json", .{}));
    try std.testing.expect(!matchGlob("*.json", "package.js", .{}));
}

test "json-languageservice glob: extended and globstar" {
    const opts = glob.GlobOptions{ .extended = true, .globstar = true };
    try std.testing.expect(matchGlob("/foo/*", "/foo/bar", opts));
    try std.testing.expect(!matchGlob("/foo/*", "/foo/bar/baz", opts));
    try std.testing.expect(matchGlob("/foo/**", "/foo/bar/baz", opts));
    try std.testing.expect(matchGlob("**/package.json", "file:///a/b/package.json", opts));
    try std.testing.expect(matchGlob("**/package.json", "package.json", opts));
    try std.testing.expect(matchGlob("**/*.{json,jsonc}", "file:///a/b/settings.jsonc", opts));
    try std.testing.expect(!matchGlob("**/*.{json,jsonc}", "file:///a/b/settings.txt", opts));
    try std.testing.expect(matchGlob("a?c", "abc", opts));
    try std.testing.expect(!matchGlob("a?c", "abbc", opts));
    try std.testing.expect(matchGlob("[a-c].json", "b.json", opts));
    try std.testing.expect(!matchGlob("[a-c].json", "d.json", opts));
}
