// Port of `vscode-markdown-languageservice/src/languageFeatures/codeActions/util.ts`.
//
// Native adaptation: the two other helpers the code-action providers need are
// not exported by the native service modules that own them upstream, so they
// live here with their upstream definitions:
// - `rangeIntersects` from `types/range.ts`;
// - `isEmptyOrWhitespace` from `util/string.ts`.
//
// Report item: a shared `rangeIntersects` in `types/range.zig` and a shared
// `isEmptyOrWhitespace` in a `util/string.zig` would remove these copies; both
// files are outside this task's allowed edit set.
//
// Positions are zero-based UTF-8 byte columns, like the rest of the native
// service.

const std = @import("std");
const Range = @import("../../types/range.zig").Range;

/// Upstream `codeActionKindContains`.
pub fn codeActionKindContains(kind_a: []const u8, kind_b: []const u8) bool {
    if (std.mem.eql(u8, kind_a, kind_b)) return true;
    return kind_b.len > kind_a.len and
        std.mem.startsWith(u8, kind_b, kind_a) and
        kind_b[kind_a.len] == '.';
}

/// Upstream `rangeIntersects` from `types/range.ts`.
pub fn rangeIntersects(a: Range, b: Range) bool {
    if (a.containsPosition(b.start) or a.containsPosition(b.end)) return true;
    // Check the case where `a` is entirely contained in `b`.
    return b.containsPosition(a.start) or b.containsPosition(a.end);
}

/// Upstream `isEmptyOrWhitespace` from `util/string.ts` (`/^\s*$/`). The
/// native service works on UTF-8 bytes; the ASCII whitespace set covers the
/// text the Markdown parser can leave around a definition block.
pub fn isEmptyOrWhitespace(value: []const u8) bool {
    return std.mem.trim(u8, value, " \t\r\n\x0b\x0c").len == 0;
}

/// Upstream `areRangesEqual` from `types/range.ts`, used by the remove
/// code action to resolve the native diagnostic back to its link definition.
pub fn rangesEqual(a: Range, b: Range) bool {
    return a.start.line == b.start.line and a.start.character == b.start.character and
        a.end.line == b.end.line and a.end.character == b.end.character;
}

const testing = @import("std").testing;

test "code actions util: kind containment, range intersection and whitespace" {
    try testing.expect(codeActionKindContains("quickfix", "quickfix"));
    try testing.expect(codeActionKindContains("quickfix", "quickfix.foo"));
    try testing.expect(codeActionKindContains("refactor", "refactor.extract.linkDefinition"));
    try testing.expect(!codeActionKindContains("refactor", "quickfix"));
    try testing.expect(!codeActionKindContains("quickfix", "quickfixable"));

    try testing.expect(rangeIntersects(
        Range.create(0, 2, 0, 10),
        Range.create(0, 5, 0, 5),
    ));
    try testing.expect(rangeIntersects(
        Range.create(0, 2, 0, 10),
        Range.create(0, 0, 3, 0),
    ));
    try testing.expect(!rangeIntersects(
        Range.create(0, 2, 0, 10),
        Range.create(0, 11, 0, 11),
    ));

    try testing.expect(isEmptyOrWhitespace(" \t\r\n"));
    try testing.expect(!isEmptyOrWhitespace(" x "));
}
