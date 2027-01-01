// Port of `src/vs/editor/common/core/wordHelper.ts`.
// VS Code measures both search windows in UTF-16 units. The model and regex
// use UTF-8 byte offsets, so window edges must land on whole code points.
const std = @import("std");
const LinkedList = @import("../../../base/common/linkedList.zig").LinkedList;
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const RegExp = @import("regexp").RegExp;
const positions = @import("../../../base/common/utf16Position.zig");
const strings = @import("../../../base/common/strings.zig");
const timeCompat = @import("../../../base/common/timeCompat.zig");

pub const USUAL_WORD_SEPARATORS = "`~!@#$%^&*()-=+[{]}\\|;:'\",.<>/?";

pub const IWordAtPosition = struct {
    word: []const u8,
    startColumn: usize,
    endColumn: usize,
};

pub const default_word_pattern_source =
    "(-?\\d*\\.\\d\\w*)|([^\\`\\~\\!\\@\\#\\$\\%\\^\\&\\*\\(\\)\\-\\=\\+\\[\\{\\]\\}\\\\\\|\\;\\:\\'\\\"\\,\\.\\<\\>\\/\\?\\s]+)";

fn createWordRegExp(allowInWords: []const u8) RegExp {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.heap.page_allocator);
    // JavaScript's \d and \w are ASCII in the default global expression.
    source.appendSlice(std.heap.page_allocator, "(-?[0-9]*\\.[0-9][A-Za-z0-9_]*)|([^") catch unreachable;
    for (USUAL_WORD_SEPARATORS) |sep| {
        if (std.mem.indexOfScalar(u8, allowInWords, sep) != null) continue;
        source.append(std.heap.page_allocator, '\\') catch unreachable;
        source.append(std.heap.page_allocator, sep) catch unreachable;
    }
    // ECMAScript WhiteSpace and LineTerminator differ from Oniguruma's
    // Unicode space class at U+0085 and U+FEFF.
    source.appendSlice(std.heap.page_allocator, "\t-\r \u{a0}\u{1680}\u{2000}-\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}\u{feff}]+)") catch unreachable;
    return RegExp.init(source.items, .{}) catch unreachable;
}

var default_word_regexp: ?RegExp = null;

pub fn defaultWordRegExp() RegExp {
    if (default_word_regexp == null) {
        default_word_regexp = createWordRegExp("");
    }
    return default_word_regexp.?;
}

// Native regexes are immutable. Each searchIterator supplies the global
// flag and a fresh lastIndex without recompiling or changing the caller's regex.
pub fn ensureValidWordDefinition(wordDefinition: ?RegExp) RegExp {
    return wordDefinition orelse defaultWordRegExp();
}

pub const GetWordAtTextConfig = struct {
    maxLen: usize = 1000,
    windowSize: usize = 15,
    timeBudget: i64 = 150,
};

const ConfigOverrides = LinkedList(struct {
    value: GetWordAtTextConfig,
    allocator: std.mem.Allocator,
});

// The head is the most recent override. An empty list uses the immutable
// built-in defaults, avoiding an allocation for the permanent last entry.
threadlocal var default_config: ConfigOverrides = .empty;

pub fn setDefaultGetWordAtTextConfig(allocator: std.mem.Allocator, value: GetWordAtTextConfig) !IDisposable {
    const node = try default_config.unshift(allocator, .{ .value = value, .allocator = allocator });
    return IDisposable.from(ConfigOverrides.Node, node, removeConfig);
}

fn removeConfig(node: *ConfigOverrides.Node) void {
    default_config.remove(node.element.allocator, node);
}

/// Returns a word borrowed from `text`. The caller must keep `text` alive for
/// as long as the result is used, or copy `word`.
pub fn getWordAtText(io: std.Io, column: usize, wordDefinition: ?RegExp, text: []const u8, textOffset: usize) ?IWordAtPosition {
    return getWordAtTextWithConfig(io, column, wordDefinition, text, textOffset, defaultConfig());
}

fn defaultConfig() GetWordAtTextConfig {
    return if (default_config.peekFirst()) |entry| entry.value else .{};
}

/// Tokenization passes a slice of an embedded language. Keep its prefix for
/// the UTF-16 column calculation when the long-line window is needed.
pub fn getWordAtTextInRange(io: std.Io, column: usize, wordDefinition: ?RegExp, line: []const u8, start: usize, end: usize) ?IWordAtPosition {
    return getWordAtTextImpl(io, column, wordDefinition, line[start..end], start, line[0..start], defaultConfig());
}

pub fn getWordAtTextWithConfig(io: std.Io, column: usize, wordDefinition: ?RegExp, text: []const u8, textOffset: usize, config: GetWordAtTextConfig) ?IWordAtPosition {
    return getWordAtTextImpl(io, column, wordDefinition, text, textOffset, null, config);
}

fn getWordAtTextImpl(io: std.Io, column: usize, wordDefinition: ?RegExp, text: []const u8, textOffset: usize, prefix: ?[]const u8, config: GetWordAtTextConfig) ?IWordAtPosition {
    const regex = ensureValidWordDefinition(wordDefinition);

    if (column <= textOffset) return null;
    const pos = column - 1 - textOffset;
    if (pos > text.len) return null;

    // A UTF-16 unit occupies at most three UTF-8 bytes. Bound the length
    // check even on very long lines, then take the upstream substring once.
    if (text.len > config.maxLen and
        (text.len > 3 *| config.maxLen or positions.utf16OffsetForColumn(text, text.len + 1) - 1 > config.maxLen))
    {
        const half = config.maxLen / 2;
        // Upstream substring(column - half, column + half) uses the absolute,
        // one-based column even when the text starts at a language boundary.
        const offset_units = if (prefix) |before| positions.utf16OffsetForColumn(before, before.len + 1) - 1 else textOffset;
        if (offset_units >= half) return null; // The substring starts after the position.
        const from = strings.safeUtf8Prefix(text, pos).len;
        var window = WordWindow{ .start = from };
        const start = window.extendLeft(text, half - 1 - offset_units);
        const end = from + (positions.columnForUtf16Offset(text[from..], half + offset_units + 2) - 1);
        return searchWord(io, regex, text[start..end], textOffset + start, pos - start, config);
    }
    return searchWord(io, regex, text, textOffset, pos, config);
}

/// Walk each scalar once across successive regex windows. Count both units
/// when a window edge falls between the halves of a surrogate pair.
const WordWindow = struct {
    start: usize,
    units: usize = 0,

    fn extendLeft(self: *WordWindow, text: []const u8, distance: usize) usize {
        while (self.start > 0 and self.units < distance) {
            self.start = strings.safeUtf8Prefix(text, self.start - 1).len;
            self.units += if (text[self.start] >= 0xf0) @as(usize, 2) else 1;
        }
        return self.start;
    }
};

fn searchWord(io: std.Io, regex: RegExp, text: []const u8, textOffset: usize, pos: usize, config: GetWordAtTextConfig) ?IWordAtPosition {
    const t1 = timeCompat.milliTimestamp(io);
    var window = WordWindow{ .start = pos };
    var previous_start: ?usize = null;
    var match: ?Match = null;
    var i: usize = 1;
    while (true) : (i += 1) {
        if (timeCompat.milliTimestamp(io) - t1 >= config.timeBudget) break;

        const start = window.extendLeft(text, config.windowSize *| i);
        const this_match = findRegexMatchEnclosingPosition(regex, text, pos, previous_start, start);

        if (this_match == null and match != null) {
            // Stop: we already have a match from a previous window.
            break;
        }
        match = this_match;

        if (start == 0) break;
        previous_start = start;
    }

    if (match) |found| {
        return .{
            .word = text[found.index .. found.index + found.len],
            .startColumn = textOffset + 1 + found.index,
            .endColumn = textOffset + 1 + found.index + found.len,
        };
    }
    return null;
}

const Match = struct {
    index: usize,
    len: usize,
};

fn findRegexMatchEnclosingPosition(regex: RegExp, text: []const u8, pos: usize, stop_pos: ?usize, start: usize) ?Match {
    var iterator = regex.searchIterator(text, start);
    while (iterator.next()) |result| {
        defer result.deinit();
        const index = result.index();
        const len = result.length();
        const end = index + len;
        if (index <= pos and end >= pos) {
            return .{ .index = index, .len = len };
        } else if (stop_pos != null and index > stop_pos.?) {
            return null;
        }
    }
    return null;
}

test "wordHelper: english word at position" {
    const text = "This text has some  words. ";
    try std.testing.expectEqualStrings("This", getWordAtText(std.testing.io, 1, null, text, 0).?.word);
    try std.testing.expectEqualStrings("This", getWordAtText(std.testing.io, 4, null, text, 0).?.word);
    try std.testing.expectEqualStrings("text", getWordAtText(std.testing.io, 6, null, text, 0).?.word);
    try std.testing.expectEqualStrings("some", getWordAtText(std.testing.io, 19, null, text, 0).?.word);
    try std.testing.expect(getWordAtText(std.testing.io, 20, null, text, 0) == null);
    try std.testing.expectEqualStrings("words", getWordAtText(std.testing.io, 21, null, text, 0).?.word);
}

test "wordHelper: end-of-line position finds the last word" {
    const text = "abc";
    try std.testing.expectEqualStrings("abc", getWordAtText(std.testing.io, 4, null, text, 0).?.word);
    try std.testing.expect(getWordAtText(std.testing.io, 5, null, text, 0) == null);
}

test "wordHelper: windowed search finds words in long lines" {
    const allocator = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendNTimes(allocator, ' ', 2000);
    try text.appendSlice(allocator, "word");
    const line = text.items;

    const at_end = getWordAtText(std.testing.io, 2004, null, line, 0).?;
    try std.testing.expectEqualStrings("word", at_end.word);
    try std.testing.expectEqual(@as(usize, 2001), at_end.startColumn);
    try std.testing.expectEqual(@as(usize, 2005), at_end.endColumn);

    try std.testing.expect(getWordAtText(std.testing.io, 2000, null, line, 0) == null);
}

test "wordHelper: numbers and punctuation" {
    const text = "foo.bar 12.5 -x";
    try std.testing.expectEqualStrings("foo", getWordAtText(std.testing.io, 1, null, text, 0).?.word);
    try std.testing.expectEqualStrings("12.5", getWordAtText(std.testing.io, 9, null, text, 0).?.word);
    try std.testing.expectEqualStrings("x", getWordAtText(std.testing.io, 15, null, text, 0).?.word);
}

test "wordHelper: long UTF-8 words use UTF-16 window sizes and absolute byte columns" {
    const config = GetWordAtTextConfig{ .maxLen = 6, .windowSize = 1 };
    const line = "甲乙丙丁戊己庚辛";
    const offset = 1;
    const word = getWordAtTextWithConfig(std.testing.io, offset + "甲乙丙".len + 1, null, line, offset, config).?;
    try std.testing.expectEqualStrings("丙丁戊己庚辛", word.word);
    try std.testing.expectEqual(offset + "甲乙".len + 1, word.startColumn);
    try std.testing.expectEqual(offset + line.len + 1, word.endColumn);

    const override = try setDefaultGetWordAtTextConfig(std.testing.allocator, config);
    defer override.dispose();
    const embedded = getWordAtTextInRange(std.testing.io, "前甲乙丙".len + 1, null, "前" ++ line, "前".len, "前".len + line.len).?;
    try std.testing.expectEqualStrings(word.word, embedded.word);
    try std.testing.expectEqual("前甲乙".len + 1, embedded.startColumn);

    const supplementary = "a😀bc字😀d";
    const around = getWordAtTextWithConfig(std.testing.io, "a😀b".len + 1, null, supplementary, 0, config).?;
    try std.testing.expectEqualStrings("😀bc字😀", around.word);
}

test "wordHelper: default word regexp uses JavaScript digit, word and whitespace classes" {
    try std.testing.expectEqualStrings("1.2", getWordAtText(std.testing.io, 1, null, "1.2字", 0).?.word);
    try std.testing.expectEqualStrings("x", getWordAtText(std.testing.io, 1, null, "x\u{feff}y", 0).?.word);
    try std.testing.expectEqualStrings("x\u{85}y", getWordAtText(std.testing.io, 1, null, "x\u{85}y", 0).?.word);
}

test "wordHelper: disposing config overrides restores the remaining defaults" {
    const first = try setDefaultGetWordAtTextConfig(std.testing.allocator, .{ .timeBudget = 0 });
    const disabled = getWordAtText(std.testing.io, 1, null, "abc", 0);
    const second = try setDefaultGetWordAtTextConfig(std.testing.allocator, .{ .maxLen = 2 });
    const nested = getWordAtText(std.testing.io, 1, null, "abc", 0);
    first.dispose();
    const remaining = getWordAtText(std.testing.io, 1, null, "abc", 0);
    second.dispose();
    try std.testing.expect(disabled == null);
    try std.testing.expectEqualStrings("ab", nested.?.word);
    try std.testing.expectEqualStrings("ab", remaining.?.word);
    try std.testing.expectEqualStrings("abc", getWordAtText(std.testing.io, 1, null, "abc", 0).?.word);
}

test "wordHelper: expand past the first regex window (#96013)" {
    const word = getWordAtText(std.testing.io, 28, null, "int abcdefhijklmnopqwvrstxyz;", 0).?;
    try std.testing.expectEqual(5, word.startColumn);
    try std.testing.expectEqual(29, word.endColumn);
}
