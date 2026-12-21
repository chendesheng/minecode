const std = @import("std");
const unicode = std.unicode;
const fmt = std.fmt;
const Allocator = std.mem.Allocator;
const Utf8Iterator = std.unicode.Utf8Iterator;
const re = @import("regexp");
const grapheme = @import("graphemeBreak.zig");
const RegExp = re.RegExp;
const RegExpOptions = re.Options;
const escapeRegExp = re.escapeRegExp;

/// JavaScript String.prototype.trim at the UTF-8 boundary. The editor
/// indentation helpers below deliberately recognize just spaces and tabs.
pub fn trimJsWhitespace(value: []const u8) []const u8 {
    const view = std.unicode.Utf8View.init(value) catch return value;
    var iterator = view.iterator();
    var start: ?usize = null;
    var end: usize = 0;
    while (iterator.nextCodepointSlice()) |bytes| {
        const cp = std.unicode.utf8Decode(bytes) catch return value;
        switch (cp) {
            0x09...0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => continue,
            else => {},
        }
        if (start == null) start = iterator.i - bytes.len;
        end = iterator.i;
    }
    return value[start orelse end .. end];
}

pub fn firstNonWhitespaceIndex(str: []const u8) ?usize {
    for (str, 0..) |c, i| {
        if (c != ' ' and c != '\t') {
            return i;
        }
    }
    return null;
}

test "firstNonWhitespaceIndex" {
    try std.testing.expectEqual(null, firstNonWhitespaceIndex(""));
    try std.testing.expectEqual(null, firstNonWhitespaceIndex("  "));
    try std.testing.expectEqual(0, firstNonWhitespaceIndex("Hello"));
    try std.testing.expectEqual(1, firstNonWhitespaceIndex(" Hello"));
    try std.testing.expectEqual(0, firstNonWhitespaceIndex("Hello "));
}

/// Returns the leading whitespace of the given string, i.e. the longest
/// prefix consisting of spaces and tabs.
pub fn getLeadingWhitespace(str: []const u8) []const u8 {
    const index = firstNonWhitespaceIndex(str);
    return str[0 .. index orelse str.len];
}

pub fn lastNonWhitespaceIndex(str: []const u8) ?usize {
    if (str.len == 0) {
        return null;
    }

    var i = str.len - 1;
    while (true) {
        if (str[i] != ' ' and str[i] != '\t') {
            return i;
        }

        if (i > 0) {
            i -= 1;
        } else {
            return null;
        }
    }
}

test "lastNonWhitespaceIndex" {
    try std.testing.expectEqual(null, lastNonWhitespaceIndex(""));
    try std.testing.expectEqual(null, lastNonWhitespaceIndex("  "));
    try std.testing.expectEqual(4, lastNonWhitespaceIndex("Hello"));
    try std.testing.expectEqual(4, lastNonWhitespaceIndex("Hello "));
    try std.testing.expectEqual(5, lastNonWhitespaceIndex(" Hello"));
}

pub fn isBasicASCII(str: []const u8) bool {
    for (str) |c| {
        if (c == '\t' or c == '\n' or c == '\r' or (0x20 <= c and c <= 0x7e)) {
            continue;
        }
        return false;
    }
    return true;
}

test "isBasicASCII" {
    try std.testing.expectEqual(true, isBasicASCII("Hello"));
    try std.testing.expectEqual(false, isBasicASCII("Hello\x0080"));
}

/// Regex source matching LINE SEPARATOR (U+2028) or PARAGRAPH SEPARATOR (U+2029).
pub const UNUSUAL_LINE_TERMINATORS = "[\u{2028}\u{2029}]";

fn isAllAsciiBytes(str: []const u8) bool {
    var i: usize = 0;
    const Vec = @Vector(16, u8);
    const high_bit: Vec = @splat(0x80);
    const zero: Vec = @splat(0);
    while (i + 16 <= str.len) : (i += 16) {
        const chunk: Vec = str[i..][0..16].*;
        if (@reduce(.Or, (chunk & high_bit) != zero)) return false;
    }
    while (i < str.len) : (i += 1) {
        if (str[i] >= 0x80) return false;
    }
    return true;
}

pub fn containsRTL(str: []const u8) bool {
    if (isAllAsciiBytes(str)) return false;
    // https://github.com/alexdima/unicode-utils/blob/main/rtl-test.js
    //(?:[\u05BE\u05C0\u05C3\u05C6\u05D0-\u05F4\u0608\u060B\u060D\u061B-\u064A\u066D-\u066F\u0671-\u06D5\u06E5\u06E6\u06EE\u06EF\u06FA-\u0710\u0712-\u072F\u074D-\u07A5\u07B1-\u07EA\u07F4\u07F5\u07FA\u07FE-\u0815\u081A\u0824\u0828\u0830-\u0858\u085E-\u088E\u08A0-\u08C9\u200F\uFB1D\uFB1F-\uFB28\uFB2A-\uFD3D\uFD50-\uFDC7\uFDF0-\uFDFC\uFE70-\uFEFC]|\uD802[\uDC00-\uDD1B\uDD20-\uDE00\uDE10-\uDE35\uDE40-\uDEE4\uDEEB-\uDF35\uDF40-\uDFFF]|\uD803[\uDC00-\uDD23\uDE80-\uDEA9\uDEAD-\uDF45\uDF51-\uDF81\uDF86-\uDFF6]|\uD83A[\uDC00-\uDCCF\uDD00-\uDD43\uDD4B-\uDFFF]|\uD83B[\uDC00-\uDEBB])/;
    const utf8View = std.unicode.Utf8View.init(str) catch return false;
    var it = utf8View.iterator();
    while (it.nextCodepoint()) |c| {
        if (c == 0x05BE or c == 0x05C0 or c == 0x05C3 or c == 0x05C6 or (0x05D0 <= c and c <= 0x05F4) or c == 0x0608 or c == 0x060B or (0x060D <= c and c <= 0x061B) or (0x064A <= c and c <= 0x064A) or (0x066D <= c and c <= 0x066F) or (0x0671 <= c and c <= 0x06D5) or c == 0x06E5 or c == 0x06E6 or (0x06EE <= c and c <= 0x06EF) or (0x06FA <= c and c <= 0x0710) or (0x0712 <= c and c <= 0x072F) or (0x074D <= c and c <= 0x07A5) or (0x07B1 <= c and c <= 0x07EA) or c == 0x07F4 or c == 0x07F5 or (0x07FA <= c and c <= 0x0815) or c == 0x081A or c == 0x0824 or c == 0x0828 or (0x0830 <= c and c <= 0x0858) or (0x085E <= c and c <= 0x088E) or (0x08A0 <= c and c <= 0x08C9) or c == 0x200F or c == 0xFB1D or (0xFB1F <= c and c <= 0xFB28) or (0xFB2A <= c and c <= 0xFD3D) or (0xFD50 <= c and c <= 0xFDC7) or (0xFDF0 <= c and c <= 0xFDFC) or (0xFE70 <= c and c <= 0xFEFC) or c == 0xD802 or (0xDC00 <= c and c <= 0xDD1B) or (0xDD20 <= c and c <= 0xDE00) or (0xDE10 <= c and c <= 0xDE35) or (0xDE40 <= c and c <= 0xDEE4) or (0xDEEB <= c and c <= 0xDF35) or (0xDF40 <= c and c <= 0xDFFF) or c == 0xD803 or (0xDC00 <= c and c <= 0xDD23) or (0xDE80 <= c and c <= 0xDEA9) or (0xDEAD <= c and c <= 0xDF45) or (0xDF51 <= c and c <= 0xDF81) or (0xDF86 <= c and c <= 0xDFF6) or c == 0xD83A or (0xDC00 <= c and c <= 0xDCCF) or (0xDD00 <= c and c <= 0xDD43) or (0xDD4B <= c and c <= 0xDFFF) or c == 0xD83B or (0xDC00 <= c and c <= 0xDEBB)) {
            return true;
        }
    }
    return false;
}

pub fn containsUnusualLineTerminators(str: []const u8) bool {
    // U+2028 (E2 80 A8) and U+2029 (E2 80 A9) both start with lead byte 0xE2.
    if (std.mem.findScalar(u8, str, 0xE2) == null) return false;
    const utf8View = std.unicode.Utf8View.init(str) catch return false;
    var it = utf8View.iterator();
    while (it.nextCodepoint()) |c| {
        if (c == 0x2028 or c == 0x2029) {
            return true;
        }
    }
    return false;
}

pub fn htmlAttributeEncodeValue(allocator: Allocator, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (value) |ch| {
        switch (ch) {
            '<' => try result.appendSlice(allocator, "&lt;"),
            '>' => try result.appendSlice(allocator, "&gt;"),
            '"' => try result.appendSlice(allocator, "&quot;"),
            '\'' => try result.appendSlice(allocator, "&apos;"),
            '&' => try result.appendSlice(allocator, "&amp;"),
            else => try result.append(allocator, ch),
        }
    }
    return result.toOwnedSlice(allocator);
}

test "htmlAttributeEncodeValue" {
    const allocator = std.testing.allocator;
    const result = try htmlAttributeEncodeValue(allocator, "<Hello>");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("&lt;Hello&gt;", result);
}

/// Escapes `<`, `>` and `&` for HTML content.
pub fn escape(allocator: Allocator, html: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (html) |ch| {
        switch (ch) {
            '<' => try result.appendSlice(allocator, "&lt;"),
            '>' => try result.appendSlice(allocator, "&gt;"),
            '&' => try result.appendSlice(allocator, "&amp;"),
            else => try result.append(allocator, ch),
        }
    }
    return result.toOwnedSlice(allocator);
}

test "escape" {
    const allocator = std.testing.allocator;

    const result = try escape(allocator, "a < b > c & d");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("a &lt; b &gt; c &amp; d", result);

    const unchanged = try escape(allocator, "plain");
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings("plain", unchanged);
}

/// Do a cheap trick to better support wrapping of wide characters, treat them
/// as 2 columns. See the ranges documented in `isFullWidthCharacter` of
/// `base/common/strings.ts`.
pub fn isFullWidthCharacter(char_code: u21) bool {
    return (char_code >= 0x2E80 and char_code <= 0xD7AF) or
        (char_code >= 0xF900 and char_code <= 0xFAFF) or
        (char_code >= 0xFF01 and char_code <= 0xFF5E) or
        (char_code >= 0xFFE0 and char_code <= 0xFFE6);
}

test "isFullWidthCharacter" {
    try std.testing.expect(isFullWidthCharacter(0x4E00)); // CJK Unified Ideographs
    try std.testing.expect(isFullWidthCharacter(0xAC00)); // Hangul Syllables
    try std.testing.expect(isFullWidthCharacter(0xFF01)); // Fullwidth '!'
    try std.testing.expect(!isFullWidthCharacter('a'));
    try std.testing.expect(!isFullWidthCharacter(0xE000)); // Private Use Area
    try std.testing.expect(!isFullWidthCharacter(0xFF00)); // Halfwidth and Fullwidth Forms (the prefix)
}

pub fn isNullOrEmpty(str: ?[]const u8) bool {
    return str == null or str.?.len == 0;
}

pub fn isHighSurrogate(char_code: u16) bool {
    return 0xD800 <= char_code and char_code <= 0xDBFF;
}

pub fn isLowSurrogate(char_code: u16) bool {
    return 0xDC00 <= char_code and char_code <= 0xDFFF;
}

test "surrogates" {
    try std.testing.expect(isHighSurrogate(0xD800));
    try std.testing.expect(isHighSurrogate(0xDBFF));
    try std.testing.expect(!isHighSurrogate(0xDC00));
    try std.testing.expect(isLowSurrogate(0xDC00));
    try std.testing.expect(isLowSurrogate(0xDFFF));
    try std.testing.expect(!isLowSurrogate(0xD800));
}

/// Escapes every character that has a special meaning in a regular expression.
pub const escapeRegExpCharacters = re.escapeRegExp;

/// Whether iterating over the matches of the regular expression could loop
/// forever, because it can match the empty string.
///
/// The pattern source is needed because JavaScript's `RegExp.source` has no
/// equivalent here, and a few patterns are known to match the empty string on
/// purpose.
pub fn regExpLeadsToEndlessLoop(regexp: *const RegExp, source: []const u8) bool {
    // Exit early if it's one of these special cases which are meant to match
    // against an empty string
    if (std.mem.eql(u8, source, "^") or
        std.mem.eql(u8, source, "^$") or
        std.mem.eql(u8, source, "$") or
        std.mem.eql(u8, source, "^\\s*$"))
    {
        return false;
    }

    // We check against an empty string. If the regular expression doesn't advance
    // (e.g. ends in an endless loop) it will match an empty string.
    return regexp.matchesEmptyString();
}

test "regExpLeadsToEndlessLoop" {
    var re_star = try RegExp.init("a*", .{});
    defer re_star.deinit();
    try std.testing.expect(regExpLeadsToEndlessLoop(&re_star, "a*"));

    var re_dollar = try RegExp.init("^$", .{});
    defer re_dollar.deinit();
    try std.testing.expect(!regExpLeadsToEndlessLoop(&re_dollar, "^$"));

    var re_letter = try RegExp.init("a", .{});
    defer re_letter.deinit();
    try std.testing.expect(!regExpLeadsToEndlessLoop(&re_letter, "a"));
}

pub const UTF8_BOM_CHARACTER: []const u8 = "\xef\xbb\xbf";

pub fn startsWithUTF8BOM(str: []const u8) bool {
    return str.len >= 3 and std.mem.eql(u8, str[0..3], UTF8_BOM_CHARACTER);
}

test "startsWithUTF8BOM" {
    try std.testing.expectEqual(false, startsWithUTF8BOM(""));
    try std.testing.expectEqual(false, startsWithUTF8BOM("Hello"));
    try std.testing.expectEqual(true, startsWithUTF8BOM("\xef\xbb\xbfHello"));
}

/// ASCII case-insensitive equality, mirroring upstream `equalsIgnoreCase`.
pub fn equalsIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (std.ascii.toLower(left) != std.ascii.toLower(right)) return false;
    }
    return true;
}

test "equalsIgnoreCase" {
    try std.testing.expect(equalsIgnoreCase("", ""));
    try std.testing.expect(equalsIgnoreCase("abc", "ABC"));
    try std.testing.expect(!equalsIgnoreCase("abc", "ab"));
    try std.testing.expect(!equalsIgnoreCase("abc", "abd"));
}

/// ASCII case-insensitive suffix test, mirroring upstream `endsWithIgnoreCase`.
pub fn endsWithIgnoreCase(str: []const u8, candidate: []const u8) bool {
    if (candidate.len > str.len) return false;
    return equalsIgnoreCase(str[str.len - candidate.len ..], candidate);
}

test "endsWithIgnoreCase" {
    try std.testing.expect(endsWithIgnoreCase("", ""));
    try std.testing.expect(endsWithIgnoreCase("abc", "ABC"));
    try std.testing.expect(endsWithIgnoreCase("abc", "bc"));
    try std.testing.expect(!endsWithIgnoreCase("abc", "ab"));
    try std.testing.expect(!endsWithIgnoreCase("abc", "abcd"));
}

/// ASCII case-insensitive prefix test, mirroring upstream `startsWithIgnoreCase`.
pub fn startsWithIgnoreCase(str: []const u8, candidate: []const u8) bool {
    return candidate.len <= str.len and equalsIgnoreCase(str[0..candidate.len], candidate);
}

test "startsWithIgnoreCase" {
    try std.testing.expect(startsWithIgnoreCase("", ""));
    try std.testing.expect(startsWithIgnoreCase("Hello", "He"));
    try std.testing.expect(startsWithIgnoreCase("Hello", "he"));
    try std.testing.expect(!startsWithIgnoreCase("Hello", "hello world"));
    try std.testing.expect(!startsWithIgnoreCase("Hello", "Lo"));
}

pub fn escapeNewLine(str: []const u8, allocator: Allocator) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (str) |ch| {
        if (ch == '\n') {
            try result.appendSlice(allocator, "\\n");
        } else if (ch == '\r') {
            try result.appendSlice(allocator, "\\r");
        } else {
            try result.append(allocator, ch);
        }
    }
    return result.toOwnedSlice(allocator);
}

test "escapeNewLine" {
    const allocator = std.testing.allocator;

    const result = try escapeNewLine("Hello\nWorld\r\n", allocator);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Hello\\nWorld\\r\\n", result);

    const result2 = try escapeNewLine("Hello\nWorld\r\n", allocator);
    defer allocator.free(result2);
    try std.testing.expectEqualStrings("Hello\\nWorld\\r\\n", result2);
}

pub fn singleLetterHash(n: u64) u8 {
    const LETTERS_CNT: u8 = ('Z' - 'A' + 1);

    const n1 = @as(u8, @intCast(@mod(n, @as(u64, @intCast(2 * LETTERS_CNT)))));

    if (n1 < LETTERS_CNT) {
        return 'a' + n1;
    }

    return 'A' + n1 - LETTERS_CNT;
}

test "singleLetterHash" {
    for (0..25, 'a'..'z') |i, c| {
        try std.testing.expectEqual(c, singleLetterHash(i));
    }
    for (26..51, 'A'..'Z') |i, c| {
        try std.testing.expectEqual(c, singleLetterHash(i));
    }
    for (52..77, 'a'..'z') |i, c| {
        try std.testing.expectEqual(c, singleLetterHash(i));
    }
    for (78..103, 'A'..'Z') |i, c| {
        try std.testing.expectEqual(c, singleLetterHash(i));
    }
}

pub fn concat(allocator: Allocator, stra: []const u8, strb: []const u8) !std.ArrayList(u8) {
    var result: std.ArrayList(u8) = .empty;
    try result.appendSlice(allocator, stra);
    try result.appendSlice(allocator, strb);
    return result;
}

test "concat" {
    const allocator = std.testing.allocator;
    var result = try concat(allocator, "Hello", "World");
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("HelloWorld", result.items);
}

/// Owned-or-borrowed UTF-8 string (Cow).
///
/// Mirrors JavaScript's immutable `string` semantics for `PieceTree` / `TextModel`
/// read APIs: substrings contained within a single piece-table buffer are returned
/// borrowed with zero allocation, while substrings that span pieces or undergo EOL
/// conversion own their backing buffer.
///
/// `items` is a direct `[]const u8` field (no union tag branch on reads) and is
/// source-compatible with `std.ArrayList(u8).items`.
pub const String = struct {
    items: []const u8,
    capacity: usize = 0,
    allocator: ?Allocator = null,

    pub const Empty: String = .{ .items = "" };

    pub fn allocPrint(allocator: Allocator, comptime format: []const u8, args: anytype) !String {
        const str = try fmt.allocPrint(allocator, format, args);
        return initOwnedSlice(allocator, str);
    }

    pub fn initOwned(allocator: Allocator, arr: std.ArrayList(u8)) String {
        if (arr.capacity == 0) {
            return Empty;
        }
        return .{
            .items = arr.items,
            .capacity = arr.capacity,
            .allocator = allocator,
        };
    }

    pub fn initOwnedSlice(allocator: Allocator, slice: []u8) String {
        if (slice.len == 0) return Empty;
        return .{
            .items = slice,
            .capacity = slice.len,
            .allocator = allocator,
        };
    }

    pub fn initBorrowed(str: []const u8) String {
        return .{ .items = str };
    }

    pub fn dupe(allocator: Allocator, str: []const u8) !String {
        if (str.len == 0) return Empty;
        const buf = try allocator.dupe(u8, str);
        return initOwnedSlice(allocator, buf);
    }

    pub fn deinit(self: String) void {
        if (self.allocator) |allocator| {
            if (self.capacity > 0) {
                allocator.free(@constCast(self.items.ptr[0..self.capacity]));
            }
        }
    }

    pub fn ensureOwned(self: *String, allocator: Allocator) !void {
        if (self.allocator != null) return;
        if (self.items.len == 0) {
            self.* = Empty;
            return;
        }
        const copy = try allocator.dupe(u8, self.items);
        self.* = initOwnedSlice(allocator, copy);
    }

    pub fn isOwned(self: String) bool {
        return self.allocator != null;
    }

    pub fn isEmpty(self: String) bool {
        return self.items.len == 0;
    }

    pub fn eql(self: String, other: String) bool {
        return std.mem.eql(u8, self.items, other.items);
    }

    pub fn len(self: String) usize {
        return self.items.len;
    }

    pub fn substring(self: String, start: usize, end: usize) String {
        return initBorrowed(self.items[start..end]);
    }

    /// Converts to an owned `std.ArrayList(u8)`, transferring ownership without
    /// copying when `allocator` owns the backing buffer.
    pub fn toArrayList(self: *String, allocator: Allocator) !std.ArrayList(u8) {
        if (self.allocator) |owner| {
            if (owner.ptr == allocator.ptr and owner.vtable == allocator.vtable) {
                var list = std.ArrayList(u8).fromOwnedSlice(@constCast(self.items.ptr[0..self.capacity]));
                list.items.len = self.items.len;
                self.* = Empty;
                return list;
            }
        }
        var list = try std.ArrayList(u8).initCapacity(allocator, self.items.len);
        list.appendSliceAssumeCapacity(self.items);
        if (self.isOwned()) {
            self.deinit();
            self.* = Empty;
        }
        return list;
    }

    /// Transfers ownership to the caller and resets an owned source to `Empty`
    /// so it cannot retain a dangling pointer or double-free.
    pub fn move(self: *String) String {
        const moved = self.*;
        if (self.allocator != null) {
            self.* = Empty;
        }
        return moved;
    }

    pub fn isBasicASCII_(self: String) bool {
        return isBasicASCII(self.items);
    }

    pub fn containsRTL_(self: String) bool {
        return containsRTL(self.items);
    }

    pub fn containsUnusualLineTerminators_(self: String) bool {
        return containsUnusualLineTerminators(self.items);
    }
};

test "String.initBorrowed" {
    const str = String.initBorrowed("Hello");
    defer str.deinit();
    try std.testing.expectEqualStrings("Hello", str.items);
}

test "String.initOwned" {
    const allocator = std.testing.allocator;
    var arr: std.ArrayList(u8) = .empty;
    try arr.appendSlice(allocator, "Hello");
    const str = String.initOwned(allocator, arr);
    defer str.deinit();
    try std.testing.expectEqualStrings("Hello", str.items);
}

test "String.allocPrint" {
    const allocator = std.testing.allocator;
    const str = try String.allocPrint(allocator, "Hello {d}", .{123});
    defer str.deinit();
    try std.testing.expectEqualStrings("Hello 123", str.items);
}

test "String.ensureOwned" {
    const allocator = std.testing.allocator;
    var str = String.initBorrowed("Hello");
    defer str.deinit();
    try std.testing.expectEqual(false, str.isOwned());
    try str.ensureOwned(allocator);
    try std.testing.expectEqual(true, str.isOwned());
    try str.ensureOwned(allocator);
    try std.testing.expectEqual(true, str.isOwned());
}

test "String.isEmpty" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(true, String.Empty.isEmpty());
    var str = String.initBorrowed("Hello");
    defer str.deinit();
    try std.testing.expectEqual(false, str.isEmpty());

    const arr: std.ArrayList(u8) = .empty;
    str = String.initOwned(allocator, arr);
    defer str.deinit();
    try std.testing.expectEqual(true, str.isEmpty());
}

test "String.eql" {
    const allocator = std.testing.allocator;
    var arr: std.ArrayList(u8) = .empty;
    try arr.appendSlice(allocator, "Hello");
    const str = String.initOwned(allocator, arr);
    defer str.deinit();
    const str2 = String.initBorrowed("Hello");
    defer str2.deinit();

    try std.testing.expectEqual(true, str.eql(str2));
    try std.testing.expectEqual(false, str.eql(String.initBorrowed("World")));
    try std.testing.expectEqual(true, str.eql(str2));
}

test "String.len" {
    const allocator = std.testing.allocator;
    var arr: std.ArrayList(u8) = .empty;
    try arr.appendSlice(allocator, "Hello");
    const str = String.initOwned(allocator, arr);
    defer str.deinit();
    try std.testing.expectEqual(5, str.len());
    try std.testing.expectEqual(0, String.Empty.len());
}

test "String.toArrayList transfers capacity with the original allocator" {
    const allocator = std.testing.allocator;
    var buffer = try std.ArrayList(u8).initCapacity(allocator, 64);
    buffer.appendSliceAssumeCapacity("hello");
    var string = String.initOwned(allocator, buffer);
    var result = try string.toArrayList(allocator);
    defer result.deinit(allocator);
    try std.testing.expect(result.items.ptr == buffer.items.ptr);
    try std.testing.expectEqual(buffer.capacity, result.capacity);
    try std.testing.expectEqualStrings("hello", result.items);
    try std.testing.expect(!string.isOwned());
}

test "String.toArrayList preserves ownership when copying fails" {
    var string = try String.dupe(std.testing.allocator, "hello");
    defer string.deinit();
    var storage: [64]u8 = undefined;
    var destination = std.heap.FixedBufferAllocator.init(storage[0..0]);
    try std.testing.expectError(error.OutOfMemory, string.toArrayList(destination.allocator()));
    try std.testing.expect(string.isOwned());
    try std.testing.expectEqualStrings("hello", string.items);
    destination = .init(&storage);
    var result = try string.toArrayList(destination.allocator());
    defer result.deinit(destination.allocator());
    try std.testing.expect(!string.isOwned());
    try std.testing.expectEqualStrings("hello", result.items);
}

test "String.move" {
    const allocator = std.testing.allocator;
    var arr: std.ArrayList(u8) = .empty;
    try arr.appendSlice(allocator, "Hello");
    var str = String.initOwned(allocator, arr);

    const str2 = str.move();
    defer str2.deinit();

    // Source is reset to Empty and does not dangle or double-free.
    try std.testing.expectEqualStrings("", str.items);
    str.deinit();
    try std.testing.expectEqualStrings("Hello", str2.items);
}

test "String.move borrowed" {
    var str = String.initBorrowed("Hello");
    defer str.deinit();

    const str2 = str.move();
    defer str2.deinit();

    try std.testing.expectEqualStrings("Hello", str2.items);
}

pub fn getNextCodePoint(text: []const u8, len: usize, offset: usize) !u21 {
    std.debug.assert(offset < len);
    var it = Utf8Iterator{
        .bytes = text,
        .i = offset,
    };
    return try it.nextCodepoint();
}

pub fn getNextCodePointSize(text: []const u8, len: usize, offset: usize) !usize {
    std.debug.assert(offset < len);
    var it = Utf8Iterator{
        .bytes = text,
        .i = offset,
    };
    return (try it.nextCodepointSlice()).len;
}

fn initArrayList(allocator: Allocator, str: []const u8) !std.ArrayList(u8) {
    var arr: std.ArrayList(u8) = .empty;
    try arr.appendSlice(allocator, str);
    return arr;
}

pub fn createRegExp(allocator: Allocator, searchString: []const u8, isRegex: bool, wholeWord: bool, options: RegExpOptions) !RegExp {
    if (searchString.len == 0) {
        unreachable;
    }

    if (isRegex and !wholeWord) {
        return try RegExp.init(searchString, options);
    }

    var escapedSearchString = if (isRegex) try initArrayList(allocator, searchString) else try escapeRegExp(allocator, searchString);
    defer escapedSearchString.deinit(allocator);

    if (wholeWord) {
        try escapedSearchString.insertSlice(allocator, 0, "\\b");
        try escapedSearchString.appendSlice(allocator, "\\b");
    }

    return RegExp.init(escapedSearchString.items, options);
}

test "createRegExp" {
    const allocator = std.testing.allocator;
    const regex = try createRegExp(allocator, "Hello?", false, false, .{});
    defer regex.deinit();
    try std.testing.expect(regex.isMatch("Hello?"));
}

test "createRegExp wholeWord" {
    const allocator = std.testing.allocator;
    const regex = try createRegExp(allocator, "Hell", false, true, .{});
    defer regex.deinit();
    try std.testing.expect(!regex.isMatch("Hello"));
    try std.testing.expect(!regex.isMatch("eHell"));
    try std.testing.expect(regex.isMatch("Hell"));
    try std.testing.expect(regex.isMatch("e Hell ye"));
}

pub fn containsEnglishLetter(str: []const u8) bool {
    for (str) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z' => return true,
            else => continue,
        }
    }
    return false;
}

test "containsEnglishLetter" {
    try std.testing.expect(containsEnglishLetter("z"));
    try std.testing.expect(containsEnglishLetter("Z"));
    try std.testing.expect(!containsEnglishLetter("123"));
}

pub fn containsLF(str: []const u8) bool {
    return std.mem.indexOf(u8, str, "\n") != null;
}

test "containsLF" {
    try std.testing.expect(containsLF("Hello\nWorld"));
    try std.testing.expect(!containsLF("HelloWorld"));
}

/// Splits `str` on `\r\n`, `\r`, and `\n` boundaries. The returned slices
/// point into `str`; the returned list must be deinitialized by the caller.
pub fn splitLines(allocator: Allocator, str: []const u8) !std.ArrayList([]const u8) {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(allocator);

    var start: usize = 0;
    var i: usize = 0;
    while (i < str.len) : (i += 1) {
        if (str[i] == '\n') {
            try result.append(allocator, str[start..i]);
            start = i + 1;
        } else if (str[i] == '\r') {
            try result.append(allocator, str[start..i]);
            if (i + 1 < str.len and str[i + 1] == '\n') {
                i += 1;
            }
            start = i + 1;
        }
    }
    try result.append(allocator, str[start..]);
    return result;
}

test "splitLines" {
    const allocator = std.testing.allocator;

    var lines = try splitLines(allocator, "a\nb\r\nc\rd");
    defer lines.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), lines.items.len);
    try std.testing.expectEqualStrings("a", lines.items[0]);
    try std.testing.expectEqualStrings("b", lines.items[1]);
    try std.testing.expectEqualStrings("c", lines.items[2]);
    try std.testing.expectEqualStrings("d", lines.items[3]);

    var empty = try splitLines(allocator, "");
    defer empty.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), empty.items.len);
    try std.testing.expectEqualStrings("", empty.items[0]);

    var trailing = try splitLines(allocator, "a\n");
    defer trailing.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), trailing.items.len);
    try std.testing.expectEqualStrings("", trailing.items[1]);
}

/// Like `splitLines`, but each returned line keeps its trailing separator.
/// The returned strings are owned by the caller.
pub fn splitLinesIncludeSeparators(allocator: Allocator, str: []const u8) !std.ArrayList([]u8) {
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |line| allocator.free(line);
        result.deinit(allocator);
    }

    var start: usize = 0;
    var i: usize = 0;
    while (i < str.len) : (i += 1) {
        switch (str[i]) {
            '\r' => if (i + 1 < str.len and str[i + 1] == '\n') {
                i += 1;
            },
            '\n' => {},
            else => continue,
        }
        try result.ensureUnusedCapacity(allocator, 1);
        result.appendAssumeCapacity(try allocator.dupe(u8, str[start .. i + 1]));
        start = i + 1;
    }
    try result.ensureUnusedCapacity(allocator, 1);
    result.appendAssumeCapacity(try allocator.dupe(u8, str[start..]));
    return result;
}

test "splitLinesIncludeSeparators" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkSplitLinesIncludeSeparators, .{});
}

fn checkSplitLinesIncludeSeparators(allocator: Allocator) !void {
    var lines = try splitLinesIncludeSeparators(allocator, "a\nb\r\nc\rd");
    defer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 4), lines.items.len);
    try std.testing.expectEqualStrings("a\n", lines.items[0]);
    try std.testing.expectEqualStrings("b\r\n", lines.items[1]);
    try std.testing.expectEqualStrings("c\r", lines.items[2]);
    try std.testing.expectEqualStrings("d", lines.items[3]);
}

/// Returns the length of the common prefix of the two strings.
pub fn commonPrefixLength(a: []const u8, b: []const u8) usize {
    const len = @min(a.len, b.len);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (a[i] != b[i]) {
            return i;
        }
    }
    return len;
}

test "commonPrefixLength" {
    try std.testing.expectEqual(@as(usize, 2), commonPrefixLength("abc", "abd"));
    try std.testing.expectEqual(@as(usize, 3), commonPrefixLength("abc", "abc"));
    try std.testing.expectEqual(@as(usize, 0), commonPrefixLength("", "abc"));
    try std.testing.expectEqual(@as(usize, 2), commonPrefixLength("ab", "abc"));
}

/// Returns the length of the common suffix of the two strings.
pub fn commonSuffixLength(a: []const u8, b: []const u8) usize {
    const len = @min(a.len, b.len);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (a[a.len - 1 - i] != b[b.len - 1 - i]) {
            return i;
        }
    }
    return len;
}

test "commonSuffixLength" {
    try std.testing.expectEqual(@as(usize, 2), commonSuffixLength("abc", "xbc"));
    try std.testing.expectEqual(@as(usize, 3), commonSuffixLength("abc", "abc"));
    try std.testing.expectEqual(@as(usize, 0), commonSuffixLength("", "abc"));
    try std.testing.expectEqual(@as(usize, 2), commonSuffixLength("abc", "bc"));
}

test "getLeadingWhitespace" {
    try std.testing.expectEqualStrings("", getLeadingWhitespace(""));
    try std.testing.expectEqualStrings("", getLeadingWhitespace("abc"));
    try std.testing.expectEqualStrings("  ", getLeadingWhitespace("  abc"));
    try std.testing.expectEqualStrings("\t \t", getLeadingWhitespace("\t \tabc"));
    try std.testing.expectEqualStrings("   ", getLeadingWhitespace("   "));
}

/// Port of `fuzzyContains`: sequence containment (not substring) after ASCII
/// lowercasing.
pub fn fuzzyContains(target: []const u8, query: []const u8) bool {
    if (target.len == 0 or query.len == 0) return false;
    if (target.len < query.len) return false;
    var index: usize = 0;
    for (target) |character| {
        if (std.ascii.toLower(character) != std.ascii.toLower(query[index])) continue;
        index += 1;
        if (index == query.len) return true;
    }
    return false;
}

test "fuzzyContains matches a character sequence" {
    try std.testing.expect(fuzzyContains("src/Foo.ts", "sft"));
    try std.testing.expect(fuzzyContains("src/Foo.ts", "SRC"));
    try std.testing.expect(!fuzzyContains("src/Foo.ts", "tfs"));
    try std.testing.expect(!fuzzyContains("foo", "foobar"));
}

// ---------------------------------------------------------------------------
// UTF-8 range helpers (Zig adaptation, no upstream counterpart).
//
// The piece-tree text buffer and text search use UTF-8 byte offsets, while
// upstream `strings.ts` works with UTF-16 string indices. These helpers clamp a
// byte range to codepoint boundaries and stream codepoints without splitting a
// sequence. Kept here because the editor core and the model both need them; the
// terminal host must not be a dependency of the model.
// ---------------------------------------------------------------------------

pub fn safeUtf8Substring(str: []const u8, start: usize, end: usize) []const u8 {
    const range = safeUtf8Range(str, start, end);
    return str[range[0]..range[1]];
}

// expand range to include the whole utf8 codepoint
pub fn safeUtf8Range(str: []const u8, start: usize, end: usize) [2]usize {
    if (start == end) {
        return [2]usize{ start, end };
    }

    std.debug.assert(start < end);

    const safeStart = if (start > 0) safeUtf8Prefix(str, start).len else 0;
    if (end == str.len) {
        return [2]usize{ safeStart, end };
    }

    const right = safeUtf8Prefix(str, end).len;
    const safeEnd = if (right == end) right else right + @as(usize, @intCast(unicode.utf8ByteSequenceLength(str[right]) catch unreachable));

    return [2]usize{ safeStart, safeEnd };
}

pub fn lastCodepoint(str: []const u8, limit: usize) !u21 {
    if (limit == 0 or limit > str.len) {
        unreachable;
    }

    const last = safeUtf8Substring(str, limit - 1, limit);
    if (last.len == 0) {
        return 0;
    }
    return try unicode.utf8Decode(last);
}

pub fn safeUtf8Prefix(str: []const u8, limit: usize) []const u8 {
    const n = @min(limit, str.len);

    var i: u3 = 0;
    while (i < 4) {
        if (n < i + 1) {
            break;
        }

        const len = unicode.utf8ByteSequenceLength(str[n - i - 1]) catch {
            i += 1;
            continue;
        };

        i += 1;

        if (i == len) {
            i = 0;
            break;
        }

        if (i < len) {
            break;
        }

        unreachable;
    }

    return str[0 .. n - i];
}

pub fn Utf8StreamIterator(comptime bufSize: usize) type {
    return struct {
        const Self = @This();

        bytes: [bufSize]u8,
        bytesLen: usize,
        i: usize,
        reader: *std.Io.Reader,

        pub fn init(reader: *std.Io.Reader) Self {
            return Self{
                .bytes = undefined,
                .bytesLen = 0,
                .i = 0,
                .reader = reader,
            };
        }

        pub fn nextCodepointSlice(self: *Self) !?[]const u8 {
            if (self.tryNextCodepointSlice()) |res| {
                return res;
            } else {
                try self.read();
                return self.tryNextCodepointSlice();
            }
        }

        fn tryNextCodepointSlice(self: *Self) ?[]const u8 {
            if (self.i >= self.bytesLen) {
                return null;
            }

            const cp_len = unicode.utf8ByteSequenceLength(self.bytes[self.i]) catch {
                return null;
            };

            if (self.i + cp_len > self.bytesLen) {
                return null;
            }

            self.i += cp_len;
            return self.bytes[self.i - cp_len .. self.i];
        }

        fn read(self: *Self) !void {
            self.resetRemainingBytes();

            const n = try self.reader.readSliceShort(self.bytes[self.bytesLen..]);
            if (n == 0) return;
            self.bytesLen += n;
        }

        // move remaining bytes to start of buffer
        fn resetRemainingBytes(self: *Self) void {
            if (self.i == 0) return;
            if (self.i >= self.bytesLen) {
                self.i = 0;
                self.bytesLen = 0;
                return;
            }

            const remaining = self.bytes[self.i..self.bytesLen];
            std.mem.copyForwards(u8, &self.bytes, remaining);
            self.bytesLen = remaining.len;
            self.i = 0;
        }
    };
}

/// Port of `strings.ts` `nextCharLength`. Deliberate UTF-8 adaptation: the
/// offset and returned length are bytes (VS Code uses UTF-16 code units). The
/// boundary query starts at `offset`, so only the containing cluster is read.
pub fn nextCharLength(str: []const u8, offset: usize) usize {
    const bound = @min(offset, str.len);
    return grapheme.nextBoundary(str, bound) - bound;
}

/// Port of `strings.ts` `prevCharLength`. Returns the byte distance from
/// `offset` back to the previous grapheme boundary (the previous cluster length
/// when `offset` is a boundary). Offsets inside a multi-byte code point are the
/// UTF-8 analogue of VS Code's low-surrogate positions and are handled by the
/// shared boundary query.
pub fn prevCharLength(str: []const u8, offset: usize) usize {
    const bound = @min(offset, str.len);
    return bound - grapheme.prevBoundary(str, bound);
}

/// Port of `strings.ts` `getCharContainingOffset`: the grapheme cluster
/// containing `offset`, as `[start, end]` UTF-8 byte offsets. The upstream
/// low-surrogate adjustment is subsumed by the byte-offset char lengths above.
pub fn getCharContainingOffset(str: []const u8, offset: usize) [2]usize {
    const bound = @min(offset, str.len);
    const end = bound + nextCharLength(str, bound);
    return .{ end - prevCharLength(str, end), end };
}

/// Port of `strings.ts` `charCount`: number of extended grapheme clusters.
pub fn charCount(str: []const u8) usize {
    var count: usize = 0;
    var offset: usize = 0;
    while (offset < str.len) : (count += 1) offset = grapheme.nextBoundary(str, offset);
    return count;
}

test "empty" {
    try std.testing.expectEqualStrings("", safeUtf8Prefix("", 1));
}

test "chinese" {
    for (0..("你".len)) |i| {
        try std.testing.expectEqualStrings("", safeUtf8Prefix("你好", i));
    }

    for (("你".len)..("你好".len - 1)) |i| {
        try std.testing.expectEqualStrings("你", safeUtf8Prefix("你好", i));
    }

    try std.testing.expectEqualStrings("你好", safeUtf8Prefix("你好", "你好".len));
    try std.testing.expectEqualStrings("你好", safeUtf8Prefix("你好", "你好".len + 1));
}

test "ascii" {
    const str = "How are you?";
    for (0..str.len) |i| {
        try std.testing.expectEqualStrings(str[0..i], safeUtf8Prefix(str, i));
    }
}

test "lastCodepoint" {
    try std.testing.expectEqual('好', lastCodepoint("你好", "你好".len));
}

test "safeUtf8Substring" {
    try std.testing.expectEqualStrings("你", safeUtf8Substring("你好", 0, 2));
    try std.testing.expectEqualStrings("你", safeUtf8Substring("你好", 0, 3));
    try std.testing.expectEqualStrings("你好", safeUtf8Substring("你好", 0, 4));
    try std.testing.expectEqualStrings("你好", safeUtf8Substring("你好", 0, 5));
    try std.testing.expectEqualStrings("你好", safeUtf8Substring("你好", 0, 6));
    try std.testing.expectEqualStrings("你好吗", safeUtf8Substring("你好吗", 0, 7));
    try std.testing.expectEqualStrings("你好吗", safeUtf8Substring("你好吗", 1, 7));
    try std.testing.expectEqualStrings("你好吗", safeUtf8Substring("你好吗", 2, 7));
    try std.testing.expectEqualStrings("好", safeUtf8Substring("你好吗", 3, 6));
    try std.testing.expectEqualStrings("好吗", safeUtf8Substring("你好吗", 3, 7));
    try std.testing.expectEqualStrings("吗", safeUtf8Substring("你好吗", "你好吗".len - 1, "你好吗".len));
}

test "Utf8StreamIterator" {
    const bytes = "flatMap() 方法对数组中的每个元素应用给定的回调函数，然后将结果展开一级，返回一个新数组。它等价于在调用 map() 方法后再调用深度为 1 的 flat() 方法（arr.map(...args).flat()），但比分别调用这两个方法稍微更高效一些。";
    var reader = std.Io.Reader.fixed(bytes);
    var iter = Utf8StreamIterator(16).init(&reader);

    var utf8Iter = std.unicode.Utf8Iterator{
        .bytes = bytes,
        .i = 0,
    };

    while (utf8Iter.nextCodepointSlice()) |str| {
        if (try iter.nextCodepointSlice()) |str2| {
            try std.testing.expectEqualSlices(u8, str, str2);
        } else {
            try std.testing.expect(false);
        }
    }
}

test "grapheme char lengths use UTF-8 byte offsets" {
    try std.testing.expectEqual(@as(usize, 0), nextCharLength("", 0));
    try std.testing.expectEqual(@as(usize, 0), prevCharLength("", 0));
    try std.testing.expectEqual(@as(usize, 1), nextCharLength("abc", 0));
    try std.testing.expectEqual(@as(usize, 1), prevCharLength("abc", 1));
    try std.testing.expectEqual(@as(usize, 0), nextCharLength("abc", 3));

    // "e" + U+0301 is one 3-byte cluster.
    const combining = "e\u{0301}x";
    try std.testing.expectEqual(@as(usize, 3), nextCharLength(combining, 0));
    try std.testing.expectEqual(@as(usize, 1), nextCharLength(combining, 3));
    try std.testing.expectEqual(@as(usize, 3), prevCharLength(combining, 3));
    try std.testing.expectEqual(@as(usize, 2), prevCharLength(combining, 2));
    try std.testing.expectEqual(@as(usize, 1), prevCharLength(combining, 1));

    // Two regional indicators form one 8-byte cluster.
    const flag = "\u{1F1EF}\u{1F1F5}";
    try std.testing.expectEqual(@as(usize, 8), nextCharLength(flag, 0));
    try std.testing.expectEqual(@as(usize, 8), prevCharLength(flag, 8));

    // The ZWJ family is one 18-byte cluster.
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    try std.testing.expectEqual(@as(usize, 18), nextCharLength(family, 0));
    try std.testing.expectEqual(@as(usize, 18), prevCharLength(family, 18));
}

test "getCharContainingOffset returns the containing grapheme" {
    try std.testing.expectEqual([_]usize{ 0, 0 }, getCharContainingOffset("", 0));

    const combining = "e\u{0301}x";
    try std.testing.expectEqual([_]usize{ 0, 3 }, getCharContainingOffset(combining, 0));
    try std.testing.expectEqual([_]usize{ 0, 3 }, getCharContainingOffset(combining, 1));
    try std.testing.expectEqual([_]usize{ 0, 3 }, getCharContainingOffset(combining, 2));
    try std.testing.expectEqual([_]usize{ 3, 4 }, getCharContainingOffset(combining, 3));
    try std.testing.expectEqual([_]usize{ 3, 4 }, getCharContainingOffset(combining, 4));

    const flag = "\u{1F1EF}\u{1F1F5}";
    try std.testing.expectEqual([_]usize{ 0, 8 }, getCharContainingOffset(flag, 4));
    try std.testing.expectEqual([_]usize{ 0, 8 }, getCharContainingOffset(flag, 8));

    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    try std.testing.expectEqual([_]usize{ 0, 18 }, getCharContainingOffset(family, 1));
}

test "charCount counts grapheme clusters" {
    try std.testing.expectEqual(@as(usize, 0), charCount(""));
    try std.testing.expectEqual(@as(usize, 3), charCount("abc"));
    try std.testing.expectEqual(@as(usize, 2), charCount("e\u{0301}x"));
    try std.testing.expectEqual(@as(usize, 1), charCount("\u{1F1EF}\u{1F1F5}"));
    try std.testing.expectEqual(@as(usize, 1), charCount("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"));
}

/// Streaming adaptation of removeAnsiEscapeCodes in src/vs/base/common/strings.ts.
/// A read can split both a control sequence and a UTF-8 scalar. Keep only
/// decoder state, never an unbounded OSC payload. Incomplete controls at EOF
/// are discarded so they cannot reach a terminal.
pub const AnsiDecoder = struct {
    state: enum { text, escape, intermediate, csi, osc, osc_escape } = .text,
    scalar: [4]u8 = undefined,
    count: usize = 0,

    pub fn append(self: *AnsiDecoder, a: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
        for (bytes) |byte| {
            if (self.count != 0 and byte & 0xc0 != 0x80) try self.finish(a, out);
            if (self.count == 0 and byte < 128) {
                try self.accept(a, out, byte, &.{byte});
                continue;
            }
            self.scalar[self.count] = byte;
            self.count += 1;
            const length = unicode.utf8ByteSequenceLength(self.scalar[0]) catch {
                if (byte == 0x9b or byte == 0x9c or byte == 0x9d) {
                    self.count = 0;
                    try self.accept(a, out, byte, &.{byte});
                } else try self.finish(a, out);
                continue;
            };
            if (self.count == length) {
                const encoded = self.scalar[0..length];
                const cp = unicode.utf8Decode(encoded) catch {
                    try self.finish(a, out);
                    continue;
                };
                self.count = 0;
                try self.accept(a, out, cp, encoded);
            }
        }
    }

    pub fn finish(self: *AnsiDecoder, a: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.count != 0) try self.accept(a, out, 0xfffd, "�");
        self.count = 0;
    }

    fn accept(self: *AnsiDecoder, a: Allocator, out: *std.ArrayList(u8), cp: u21, bytes: []const u8) !void {
        switch (self.state) {
            .text => switch (cp) {
                0x1b => self.state = .escape,
                0x9b => self.state = .csi,
                0x9d => self.state = .osc,
                0x9c => {},
                else => try out.appendSlice(a, bytes),
            },
            .escape => self.state = switch (cp) {
                '[' => .csi,
                ']' => .osc,
                0x20...0x2f => .intermediate,
                else => .text,
            },
            .intermediate => if (cp < 0x20 or cp > 0x2f) {
                self.state = .text;
            },
            .csi => if (cp >= 0x40 and cp <= 0x7e) {
                self.state = .text;
            },
            .osc, .osc_escape => self.state = switch (cp) {
                7, 0x9c => .text,
                0x1b => .osc_escape,
                '\\' => if (self.state == .osc_escape) .text else .osc,
                else => .osc,
            },
        }
    }
};

pub fn removeAnsiEscapeCodes(a: Allocator, text: []const u8) ![]u8 {
    var decoder: AnsiDecoder = .{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try decoder.append(a, &out, text);
    try decoder.finish(a, &out);
    return out.toOwnedSlice(a);
}

/// Pure-ASCII case-insensitive literal substring search using 16-byte SIMD
/// first/last byte filtering. Callers must gate on basic-ASCII haystack and
/// needle so Unicode case-folding (e.g. `ß`↔`SS`, `ﬁ`↔`fi`, `K`↔`k`, `ſ`↔`s`)
/// stays on the regex engine.
pub fn findAsciiCaseInsensitive(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const last_start = haystack.len - needle.len;
    const first = needle[0];
    const last = needle[needle.len - 1];
    const first_is_alpha = std.ascii.isAlphabetic(first);
    const last_is_alpha = std.ascii.isAlphabetic(last);
    const first_lower = first | 0x20;
    const last_lower = last | 0x20;
    const Vec = @Vector(16, u8);
    const bit5: Vec = @splat(0x20);
    const first_vec: Vec = @splat(if (first_is_alpha) first_lower else first);
    const last_vec: Vec = @splat(if (last_is_alpha) last_lower else last);

    var i: usize = 0;
    while (i + 16 <= last_start + 1) : (i += 16) {
        const chunk_first: Vec = haystack[i..][0..16].*;
        const m_first = if (first_is_alpha) (chunk_first | bit5) == first_vec else chunk_first == first_vec;
        var bits: u16 = @bitCast(m_first);
        if (bits != 0 and needle.len > 1) {
            const chunk_last: Vec = haystack[i + needle.len - 1 ..][0..16].*;
            const m_last = if (last_is_alpha) (chunk_last | bit5) == last_vec else chunk_last == last_vec;
            bits &= @as(u16, @bitCast(m_last));
        }
        while (bits != 0) {
            const bit = @ctz(bits);
            const pos = i + bit;
            if (needle.len <= 2 or std.ascii.eqlIgnoreCase(haystack[pos + 1 .. pos + needle.len - 1], needle[1 .. needle.len - 1])) {
                return pos;
            }
            bits &= bits - 1;
        }
    }

    while (i <= last_start) : (i += 1) {
        const b0 = haystack[i];
        if (if (first_is_alpha) (b0 | 0x20) == first_lower else b0 == first) {
            if (needle.len == 1 or std.ascii.eqlIgnoreCase(haystack[i + 1 .. i + needle.len], needle[1..])) {
                return i;
            }
        }
    }
    return null;
}

test "findAsciiCaseInsensitive: SIMD lanes, punctuation, and edge cases" {
    try std.testing.expectEqual(@as(?usize, 0), findAsciiCaseInsensitive("abc", ""));
    try std.testing.expectEqual(@as(?usize, null), findAsciiCaseInsensitive("ab", "abc"));
    try std.testing.expectEqual(@as(?usize, 0), findAsciiCaseInsensitive("Info", "INFO"));
    try std.testing.expectEqual(@as(?usize, 4), findAsciiCaseInsensitive("xxxxzXrArEyyyy", "ZXRARE"));
    try std.testing.expectEqual(@as(?usize, null), findAsciiCaseInsensitive("012345678901234567890123456789", "ZXRARE"));

    // Verify every SIMD lane (0..15) plus tail offsets.
    var buf: [48]u8 = @splat('.');
    for (0..36) |offset| {
        @memset(&buf, '.');
        @memcpy(buf[offset .. offset + 6], "zXrArE");
        try std.testing.expectEqual(@as(?usize, offset), findAsciiCaseInsensitive(&buf, "ZXRARE"));
        try std.testing.expectEqual(@as(?usize, offset), findAsciiCaseInsensitive(&buf, "zxrare"));
    }

    // Non-alphabetic first/last bytes must match exact byte (e.g. '[' != '{').
    try std.testing.expectEqual(@as(?usize, null), findAsciiCaseInsensitive("{info}", "[INFO]"));
    try std.testing.expectEqual(@as(?usize, 20), findAsciiCaseInsensitive("....................[iNfO]....", "[INFO]"));
    // Single-character needle.
    try std.testing.expectEqual(@as(?usize, 19), findAsciiCaseInsensitive("...................Z...", "z"));
}
