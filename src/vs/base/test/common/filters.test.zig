// Port of the `fuzzyScore` cases of `src/vs/base/test/common/filters.test.ts`.
const std = @import("std");
const filters = @import("../../common/filters.zig");

fn lower(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const result = try allocator.alloc(u8, text.len);
    for (text, 0..) |character, index| result[index] = std.ascii.toLower(character);
    return result;
}

fn assertMatches(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    word: []const u8,
    decorated_word: ?[]const u8,
    options: filters.FuzzyScoreOptions,
) !void {
    var scorer = try filters.FuzzyScorer.init(allocator);
    defer scorer.deinit();
    const pattern_low = try lower(allocator, pattern);
    defer allocator.free(pattern_low);
    const word_low = try lower(allocator, word);
    defer allocator.free(word_low);
    const value = try scorer.score(pattern, pattern_low, 0, word, word_low, 0, options);
    if (decorated_word == null) {
        try std.testing.expect(value == null);
        return;
    }
    const score_value = value.?;
    defer score_value.deinit(allocator);
    const matches = try filters.createScorerMatches(allocator, score_value);
    defer allocator.free(matches);

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(allocator);
    var position: usize = 0;
    for (matches) |match| {
        try actual.appendSlice(allocator, word[position..match.start]);
        var index = match.start;
        while (index < match.end) : (index += 1) {
            try actual.append(allocator, '^');
            try actual.append(allocator, word[index]);
        }
        position = match.end;
    }
    try actual.appendSlice(allocator, word[position..]);
    try std.testing.expectEqualStrings(decorated_word.?, actual.items);
}

test "matchesFuzzy2 permits weak starts and coalesces consecutive matches" {
    const a = std.testing.allocator;
    var scorer = try filters.FuzzyScorer.init(a);
    defer scorer.deinit();
    const matches = (try scorer.matchesFuzzy2("agT", "diag-table.txt")).?;
    defer a.free(matches);
    try std.testing.expectEqualSlices(filters.Match, &.{
        .{ .start = 2, .end = 4 }, .{ .start = 5, .end = 6 },
    }, matches);
    try std.testing.expect(try scorer.matchesFuzzy2("zt", "diag-table.txt") == null);
}

test "fuzzyScore, #23215" {
    const allocator = std.testing.allocator;
    const options = filters.FuzzyScoreOptions{};
    try assertMatches(allocator, "tit", "win.tit", "win.^t^i^t", options);
    try assertMatches(allocator, "title", "win.title", "win.^t^i^t^l^e", options);
    try assertMatches(allocator, "WordCla", "WordCharacterClassifier", "^W^o^r^dCharacter^C^l^assifier", options);
    try assertMatches(allocator, "WordCCla", "WordCharacterClassifier", "^W^o^r^d^Character^C^l^assifier", options);
}

test "fuzzyScore, #23332" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "dete", "\"editor.quickSuggestionsDelay\"", null, .{});
}

test "fuzzyScore, #23190" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "c:\\do", "& 'C:\\Documents and Settings'", "& '^C^:^\\^D^ocuments and Settings'", .{});
    try assertMatches(allocator, "c:\\do", "& 'c:\\Documents and Settings'", "& '^c^:^\\^D^ocuments and Settings'", .{});
}

test "fuzzyScore, #23581" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "close", "css.lint.importStatement", "^css.^lint.imp^ort^Stat^ement", .{});
    try assertMatches(allocator, "close", "css.colorDecorators.enable", "^css.co^l^orDecorator^s.^enable", .{});
    try assertMatches(allocator, "close", "workbench.quickOpen.closeOnFocusOut", "workbench.quickOpen.^c^l^o^s^eOnFocusOut", .{});
}

test "fuzzyScore, #23458" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "highlight", "editorHoverHighlight", "editorHover^H^i^g^h^l^i^g^h^t", .{});
    try assertMatches(allocator, "hhighlight", "editorHoverHighlight", "editor^Hover^H^i^g^h^l^i^g^h^t", .{});
    try assertMatches(allocator, "dhhighlight", "editorHoverHighlight", null, .{});
}

test "fuzzyScore, #23746" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "-moz", "-moz-foo", "^-^m^o^z-foo", .{});
    try assertMatches(allocator, "moz", "-moz-foo", "-^m^o^z-foo", .{});
    try assertMatches(allocator, "moz", "-moz-animation", "-^m^o^z-animation", .{});
    try assertMatches(allocator, "moza", "-moz-animation", "-^m^o^z-^animation", .{});
}

test "fuzzyScore" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { pattern: []const u8, word: []const u8, decorated: ?[]const u8 }{
        .{ .pattern = "ab", .word = "abA", .decorated = "^a^bA" },
        .{ .pattern = "ccm", .word = "cacmelCase", .decorated = "^ca^c^melCase" },
        .{ .pattern = "bti", .word = "the_black_knight", .decorated = null },
        .{ .pattern = "ccm", .word = "camelCase", .decorated = null },
        .{ .pattern = "BK", .word = "the_black_knight", .decorated = "the_^black_^knight" },
        .{ .pattern = "KeyboardLayout=", .word = "KeyboardLayout", .decorated = null },
        .{ .pattern = "TEdit", .word = "TextEdit", .decorated = "^Text^E^d^i^t" },
        .{ .pattern = "TEdit", .word = "TextEditor", .decorated = "^Text^E^d^i^tor" },
        .{ .pattern = "TEdit", .word = "text_edit", .decorated = "^text_^e^d^i^t" },
        .{ .pattern = "ba", .word = "?AB?", .decorated = null },
        .{ .pattern = "foobar", .word = "foobar", .decorated = "^f^o^o^b^a^r" },
        .{ .pattern = "no", .word = "", .decorated = null },
        .{ .pattern = "no", .word = "match", .decorated = null },
        .{ .pattern = "ob", .word = "foobar", .decorated = null },
        .{ .pattern = "Three", .word = "HTMLHRElement", .decorated = null },
        .{ .pattern = "Three", .word = "Three", .decorated = "^T^h^r^e^e" },
        .{ .pattern = "fo", .word = "barfoo", .decorated = null },
        .{ .pattern = "fo", .word = "bar_foo", .decorated = "bar_^f^oo" },
    };
    for (cases) |case| {
        try assertMatches(allocator, case.pattern, case.word, case.decorated, .{});
    }
}

test "fuzzyScore - extended matches" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { pattern: []const u8, word: []const u8, decorated: ?[]const u8 }{
        .{ .pattern = "cmcm", .word = "camelCase", .decorated = null },
        .{ .pattern = "LLL", .word = "SVisualLoggerLogsList", .decorated = "SVisual^Logger^Logs^List" },
        .{ .pattern = "LLLL", .word = "SVilLoLosLi", .decorated = null },
        .{ .pattern = "TEdit", .word = "Textedit", .decorated = "^Text^e^d^i^t" },
        .{ .pattern = "TEditDit", .word = "TextEditorDecorationType", .decorated = "^Text^E^d^i^tor^Decorat^ion^Type" },
        .{ .pattern = "TEdit", .word = "TextEditorDecorationType", .decorated = "^Text^E^d^i^torDecorationType" },
        .{ .pattern = "Tedit", .word = "TextEdit", .decorated = "^Text^E^d^i^t" },
        .{ .pattern = "bkn", .word = "the_black_knight", .decorated = "the_^black_^k^night" },
        .{ .pattern = "bt", .word = "the_black_knight", .decorated = "the_^black_knigh^t" },
        .{ .pattern = "ccm", .word = "camelCasecm", .decorated = "^camel^Casec^m" },
        .{ .pattern = "fdm", .word = "findModel", .decorated = "^fin^d^Model" },
        .{ .pattern = "fob", .word = "foobar", .decorated = "^f^oo^bar" },
        .{ .pattern = "fobz", .word = "foobar", .decorated = null },
        .{ .pattern = "form", .word = "editor.formatOnSave", .decorated = "editor.^f^o^r^matOnSave" },
        .{ .pattern = "g p", .word = "Git: Pull", .decorated = "^Git:^ ^Pull" },
        .{ .pattern = "gip", .word = "Git: Pull", .decorated = "^G^it: ^Pull" },
        .{ .pattern = "gp", .word = "Git_Git_Pull", .decorated = "^Git_Git_^Pull" },
        .{ .pattern = "is", .word = "ImportStatement", .decorated = "^Import^Statement" },
        .{ .pattern = "is", .word = "isValid", .decorated = "^i^sValid" },
        .{ .pattern = "lowrd", .word = "lowWord", .decorated = "^l^o^wWo^r^d" },
        .{ .pattern = "myvable", .word = "myvariable", .decorated = "^m^y^v^aria^b^l^e" },
        .{ .pattern = "sl", .word = "SVisualLoggerLogsList", .decorated = "^SVisual^LoggerLogsList" },
        .{ .pattern = "sllll", .word = "SVisualLoggerLogsList", .decorated = "^SVisua^l^Logger^Logs^List" },
        .{ .pattern = "fo", .word = "bar_Foo", .decorated = "bar_^F^oo" },
        .{ .pattern = "fo", .word = "bar foo", .decorated = "bar ^f^oo" },
        .{ .pattern = "fo", .word = "bar/foo", .decorated = "bar/^f^oo" },
        .{ .pattern = "fo", .word = "bar\\foo", .decorated = "bar\\^f^oo" },
    };
    for (cases) |case| {
        try assertMatches(allocator, case.pattern, case.word, case.decorated, .{});
    }
}

fn topScoreIndex(allocator: std.mem.Allocator, pattern: []const u8, words: []const []const u8) !usize {
    var scorer = try filters.FuzzyScorer.init(allocator);
    defer scorer.deinit();
    const pattern_low = try lower(allocator, pattern);
    defer allocator.free(pattern_low);
    var top_score: i32 = -1000;
    var top_index: usize = 0;
    for (words, 0..) |word, index| {
        const word_low = try lower(allocator, word);
        defer allocator.free(word_low);
        const result = try scorer.score(pattern, pattern_low, 0, word, word_low, 0, .{});
        if (result) |value| {
            var mutable = value;
            defer mutable.deinit(allocator);
            if (value.score > top_score) {
                top_score = value.score;
                top_index = index;
            }
        }
    }
    return top_index;
}

test "topScore - fuzzyScore" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 2), try topScoreIndex(allocator, "cons", &.{ "ArrayBufferConstructor", "Console", "console" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "Foo", &.{ "foo", "Foo" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "onMess", &.{ "onmessage", "onMessage", "onThisMegaEscape" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "CC", &.{ "camelCase", "CamelCase" }));
    try std.testing.expectEqual(@as(usize, 0), try topScoreIndex(allocator, "cC", &.{ "camelCase", "CamelCase" }));
    try std.testing.expectEqual(@as(usize, 4), try topScoreIndex(allocator, "p", &.{ "parse", "posix", "pafdsa", "path", "p" }));
    try std.testing.expectEqual(@as(usize, 0), try topScoreIndex(allocator, "pa", &.{ "parse", "pafdsa", "path" }));
    try std.testing.expectEqual(@as(usize, 3), try topScoreIndex(allocator, "log", &.{ "HTMLOptGroupElement", "ScrollLogicalPosition", "SVGFEMorphologyElement", "log", "logger" }));
    try std.testing.expectEqual(@as(usize, 2), try topScoreIndex(allocator, "e", &.{ "AbstractWorker", "ActiveXObject", "else" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "workbench.sideb", &.{ "workbench.editor.defaultSideBySideLayout", "workbench.sideBar.location" }));
    try std.testing.expectEqual(@as(usize, 2), try topScoreIndex(allocator, "editor.r", &.{ "diffEditor.renderSideBySide", "editor.overviewRulerlanes", "editor.renderControlCharacter", "editor.renderWhitespace" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "-mo", &.{ "-ms-ime-mode", "-moz-columns" }));
    try std.testing.expectEqual(@as(usize, 0), try topScoreIndex(allocator, "convertModelPosition", &.{ "convertModelPositionToViewPosition", "convertViewToModelPosition" }));
    try std.testing.expectEqual(@as(usize, 0), try topScoreIndex(allocator, "is", &.{ "isValidViewletId", "import statement" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "title", &.{ "files.trimTrailingWhitespace", "window.title" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "const", &.{ "constructor", "const", "cuOnstrul" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "_lines", &.{ "_lineStarts", "_lines" }));
    try std.testing.expectEqual(@as(usize, 1), try topScoreIndex(allocator, "_lines", &.{ "_lineS", "_lines" }));
    try std.testing.expectEqual(@as(usize, 0), try topScoreIndex(allocator, "_lineS", &.{ "_lineS", "_lines" }));
}

fn expectWordMatch(allocator: std.mem.Allocator, word: []const u8, target: []const u8) !void {
    const matches = (try filters.matchesWords(allocator, word, target)) orelse return error.TestUnexpectedResult;
    defer allocator.free(matches);
}

test "matchesWords basic word filters" {
    const allocator = std.testing.allocator;
    try expectWordMatch(allocator, "alpha", "alpha");
    try expectWordMatch(allocator, "alpha", "alphasomething");
    try std.testing.expect((try filters.matchesWords(allocator, "alpha", "alp")) == null);
    try expectWordMatch(allocator, "a", "alpha");
    try std.testing.expect((try filters.matchesWords(allocator, "x", "alpha")) == null);
    try expectWordMatch(allocator, "A", "alpha");
    try expectWordMatch(allocator, "AlPh", "alPHA");
    try expectWordMatch(allocator, "Debug Console", "Open: Debug Console");
    try expectWordMatch(allocator, "gp", "Git: Pull");
    try expectWordMatch(allocator, "g p", "Git: Pull");
    try expectWordMatch(allocator, "gipu", "Git: Pull");
    try expectWordMatch(allocator, "gp", "Category: Git: Pull");
    try expectWordMatch(allocator, "gipu", "Category: Git: Pull");
    try std.testing.expect((try filters.matchesWords(allocator, "it", "Git: Pull")) == null);
    try std.testing.expect((try filters.matchesWords(allocator, "ll", "Git: Pull")) == null);
    try expectWordMatch(allocator, "git: プル", "git: プル");
    try expectWordMatch(allocator, "git プル", "git: プル");
    try expectWordMatch(allocator, "öäk", "Öhm: Älles Klar");
    try expectWordMatch(allocator, "bar", "foo-bar");
    try expectWordMatch(allocator, "bar test", "foo-bar test");
    try expectWordMatch(allocator, "fbt", "foo-bar test");
    try expectWordMatch(allocator, "bar test", "foo-bar (test)");
    try expectWordMatch(allocator, "foo bar", "foo (bar)");
    try std.testing.expect((try filters.matchesWords(allocator, "bar est", "foo-bar test")) == null);
    try std.testing.expect((try filters.matchesWords(allocator, "fo ar", "foo-bar test")) == null);
    try std.testing.expect((try filters.matchesWords(allocator, "for", "foo-bar test")) == null);
    try expectWordMatch(allocator, "foo bar", "123 foo-bar 456");
    try expectWordMatch(allocator, "foo:bar", "foo:bar");
    try expectWordMatch(allocator, "C++", "C/C++: command");
    try expectWordMatch(allocator, "foo bar", "foo-bar");
    try expectWordMatch(allocator, "foo-bar", "foo bar");
    {
        const separator_only = (try filters.matchesWords(allocator, ".", ":")) orelse return error.TestUnexpectedResult;
        defer allocator.free(separator_only);
        try std.testing.expectEqual(@as(usize, 0), separator_only.len);
    }
    try expectWordMatch(allocator, ".", ".");
}

test "matchesContiguousSubString finds case-insensitive substrings" {
    const match = filters.matchesContiguousSubString("cela", "cancelAnimationFrame()").?;
    try std.testing.expectEqual(@as(usize, 3), match.start);
    try std.testing.expectEqual(@as(usize, 7), match.end);
    try std.testing.expect(filters.matchesContiguousSubString("missing", "target") == null);
}

test "matchesSubString coalesces consecutive positions" {
    const allocator = std.testing.allocator;
    {
        const matches = (try filters.matchesSubString(allocator, "cmm", "cancelAnimationFrame()")) orelse return error.TestUnexpectedResult;
        defer allocator.free(matches);
        try std.testing.expectEqual(@as(usize, 3), matches.len);
        try std.testing.expectEqual(@as(usize, 0), matches[0].start);
        try std.testing.expectEqual(@as(usize, 9), matches[1].start);
        try std.testing.expectEqual(@as(usize, 18), matches[2].start);
    }
    {
        const matches = (try filters.matchesSubString(allocator, "abc", "abcabc")) orelse return error.TestUnexpectedResult;
        defer allocator.free(matches);
        try std.testing.expectEqual(@as(usize, 1), matches.len);
        try std.testing.expectEqual(@as(usize, 0), matches[0].start);
        try std.testing.expectEqual(@as(usize, 3), matches[0].end);
    }
    {
        const matches = (try filters.matchesSubString(allocator, "abc", "aaabbbccc")) orelse return error.TestUnexpectedResult;
        defer allocator.free(matches);
        try std.testing.expectEqual(@as(usize, 3), matches.len);
        try std.testing.expectEqual(@as(usize, 0), matches[0].start);
        try std.testing.expectEqual(@as(usize, 3), matches[1].start);
        try std.testing.expectEqual(@as(usize, 6), matches[2].start);
    }
    try std.testing.expect((try filters.matchesSubString(allocator, "aaaaaaaaaaaaaaaaaaaax", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")) == null);
}

test "prefix filters handle case sensitivity" {
    try std.testing.expect(filters.matchesStrictPrefix("", "") == null);
    try std.testing.expect(filters.matchesStrictPrefix("", "anything") != null);
    const matched = filters.matchesStrictPrefix("alpha", "alphasomething").?;
    try std.testing.expectEqual(@as(usize, 0), matched.start);
    try std.testing.expectEqual(@as(usize, 5), matched.end);
    try std.testing.expect(filters.matchesStrictPrefix("alpha", "alp") == null);
    try std.testing.expect(filters.matchesStrictPrefix("A", "alpha") == null);
    try std.testing.expect(filters.matchesStrictPrefix("AlPh", "alPHA") == null);

    try std.testing.expect(filters.matchesPrefix("alpha", "alpha") != null);
    try std.testing.expect(filters.matchesPrefix("A", "alpha") != null);
    try std.testing.expect(filters.matchesPrefix("AlPh", "alPHA") != null);
    try std.testing.expect(filters.matchesPrefix("x", "alpha") == null);
    try std.testing.expect(filters.matchesPrefix("T", "4") == null);
}

fn expectCamel(allocator: std.mem.Allocator, word: []const u8, target: []const u8, expected: []const [2]usize) !void {
    const matches = (try filters.matchesCamelCase(allocator, word, target)) orelse return error.TestUnexpectedResult;
    defer allocator.free(matches);
    try std.testing.expectEqual(expected.len, matches.len);
    for (expected, matches) |range, match| {
        try std.testing.expectEqual(range[0], match.start);
        try std.testing.expectEqual(range[1], match.end);
    }
}

test "matchesFuzzy: wildcard ranges, literal punctuation and camel case" {
    const a = std.testing.allocator;
    const wildcard = (try filters.matchesFuzzy(a, "ma*n", "origin/main-next")) orelse return error.MissingMatch;
    defer a.free(wildcard);
    try std.testing.expectEqualSlices(filters.Match, &.{.{ .start = 7, .end = 13 }}, wildcard);
    const stars = (try filters.matchesFuzzy(a, "*FOO**bar*", "xFoo+bar!")) orelse return error.MissingMatch;
    defer a.free(stars);
    try std.testing.expectEqualSlices(filters.Match, &.{.{ .start = 0, .end = 9 }}, stars);
    try std.testing.expect((try filters.matchesFuzzy(a, "v1.0", "v1X0")) == null);
    const camel = (try filters.matchesFuzzy(a, "cc", "CamelCase")) orelse return error.MissingMatch;
    defer a.free(camel);
    try std.testing.expectEqualSlices(filters.Match, &.{ .{ .start = 0, .end = 1 }, .{ .start = 5, .end = 6 } }, camel);
}

test "matchesCamelCase" {
    const allocator = std.testing.allocator;
    try std.testing.expect((try filters.matchesCamelCase(allocator, "", "")) == null);
    const empty = (try filters.matchesCamelCase(allocator, "", "anything")) orelse return error.TestUnexpectedResult;
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    try expectCamel(allocator, "alpha", "alpha", &.{.{ 0, 5 }});
    try expectCamel(allocator, "AlPhA", "alpha", &.{.{ 0, 5 }});
    try expectCamel(allocator, "alpha", "alphasomething", &.{.{ 0, 5 }});
    try std.testing.expect((try filters.matchesCamelCase(allocator, "alpha", "alp")) == null);

    try expectCamel(allocator, "c", "CamelCaseRocks", &.{.{ 0, 1 }});
    try expectCamel(allocator, "cc", "CamelCaseRocks", &.{ .{ 0, 1 }, .{ 5, 6 } });
    try expectCamel(allocator, "ccr", "CamelCaseRocks", &.{ .{ 0, 1 }, .{ 5, 6 }, .{ 9, 10 } });
    try expectCamel(allocator, "cacr", "CamelCaseRocks", &.{ .{ 0, 2 }, .{ 5, 6 }, .{ 9, 10 } });
    try expectCamel(allocator, "cacar", "CamelCaseRocks", &.{ .{ 0, 2 }, .{ 5, 7 }, .{ 9, 10 } });
    try expectCamel(allocator, "ccarocks", "CamelCaseRocks", &.{ .{ 0, 1 }, .{ 5, 7 }, .{ 9, 14 } });
    try expectCamel(allocator, "cr", "CamelCaseRocks", &.{ .{ 0, 1 }, .{ 9, 10 } });

    try expectCamel(allocator, "fba", "FooBarAbe", &.{ .{ 0, 1 }, .{ 3, 5 } });
    try expectCamel(allocator, "fbar", "FooBarAbe", &.{ .{ 0, 1 }, .{ 3, 6 } });
    try expectCamel(allocator, "fbara", "FooBarAbe", &.{ .{ 0, 1 }, .{ 3, 7 } });
    try expectCamel(allocator, "fbaa", "FooBarAbe", &.{ .{ 0, 1 }, .{ 3, 5 }, .{ 6, 7 } });
    try expectCamel(allocator, "fbaab", "FooBarAbe", &.{ .{ 0, 1 }, .{ 3, 5 }, .{ 6, 8 } });

    try expectCamel(allocator, "c2d", "canvasCreation2D", &.{ .{ 0, 1 }, .{ 14, 16 } });
    try expectCamel(allocator, "cce", "_canvasCreationEvent", &.{ .{ 1, 2 }, .{ 7, 8 }, .{ 15, 16 } });
}

test "CamelCaseFilter - #19256" {
    const allocator = std.testing.allocator;
    const first = try filters.matchesCamelCase(allocator, "Debug Console", "Open: Debug Console");
    defer if (first) |matches| allocator.free(matches);
    try std.testing.expect(first != null);
    const second = try filters.matchesCamelCase(allocator, "Debug console", "Open: Debug Console");
    defer if (second) |matches| allocator.free(matches);
    try std.testing.expect(second != null);
    const third = try filters.matchesCamelCase(allocator, "debug console", "Open: Debug Console");
    defer if (third) |matches| allocator.free(matches);
    try std.testing.expect(third != null);
}

test "fuzzyScore (first match can be weak)" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "Three", "HTMLHRElement", "H^TML^H^R^El^ement", .{ .first_match_can_be_weak = true });
    try assertMatches(allocator, "tor", "constructor", "construc^t^o^r", .{ .first_match_can_be_weak = true });
    try assertMatches(allocator, "ur", "constructor", "constr^ucto^r", .{ .first_match_can_be_weak = true });
    try std.testing.expectEqual(@as(usize, 2), try topScoreIndex(allocator, "tor", &.{ "constructor", "Thor", "cTor" }));
}

test "fuzzyScore, many matches" {
    const allocator = std.testing.allocator;
    const target = try allocator.alloc(u8, 220);
    defer allocator.free(target);
    @memset(target, 'a');
    const expected = try allocator.alloc(u8, target.len + 6);
    defer allocator.free(expected);
    var expected_index: usize = 0;
    for (target, 0..) |character, index| {
        if (index < 6) {
            expected[expected_index] = '^';
            expected_index += 1;
        }
        expected[expected_index] = character;
        expected_index += 1;
    }
    try assertMatches(allocator, "aaaaaa", target, expected, .{});
}

test "anyScore should not require a strong first match" {
    const allocator = std.testing.allocator;
    const Check = struct {
        fn run(alloc: std.mem.Allocator, word: []const u8, target: []const u8, expected: []const u8) !void {
            const pattern_low = try lower(alloc, word);
            defer alloc.free(pattern_low);
            const target_low = try lower(alloc, target);
            defer alloc.free(target_low);
            const value = try filters.anyScore(alloc, word, pattern_low, 0, target, target_low, 0);
            defer value.deinit(alloc);
            const matches = try filters.createScorerMatches(alloc, value);
            defer alloc.free(matches);
            var actual: std.ArrayList(u8) = .empty;
            defer actual.deinit(alloc);
            var position: usize = 0;
            for (matches) |match| {
                try actual.appendSlice(alloc, target[position..match.start]);
                var index = match.start;
                while (index < match.end) : (index += 1) {
                    try actual.append(alloc, '^');
                    try actual.append(alloc, target[index]);
                }
                position = match.end;
            }
            try actual.appendSlice(alloc, target[position..]);
            try std.testing.expectEqualStrings(expected, actual.items);
        }
    };
    try Check.run(allocator, "bar", "foobAr", "foo^b^A^r");
    try Check.run(allocator, "bar", "foobar", "foo^b^a^r");
}

test "configurable full match boost" {
    const allocator = std.testing.allocator;
    const prefix = "create";
    const a = "createModelServices";
    const b = "create";
    var scorer = try filters.FuzzyScorer.init(allocator);
    defer scorer.deinit();

    const boost_options = filters.FuzzyScoreOptions{ .boost_full_match = true, .first_match_can_be_weak = true };
    const a_boost = (try scorer.score(prefix, prefix, 0, a, a, 0, boost_options)).?;
    defer a_boost.deinit(allocator);
    const b_boost = (try scorer.score(prefix, prefix, 0, b, b, 0, boost_options)).?;
    defer b_boost.deinit(allocator);
    try std.testing.expect(a_boost.score < b_boost.score);

    const word_prefix = "$(symbol-function) ";
    const a_prefix = word_prefix ++ a;
    const b_prefix = word_prefix ++ b;
    const a_prefixed = (try scorer.score(prefix, prefix, 0, a_prefix, a_prefix, word_prefix.len, boost_options)).?;
    defer a_prefixed.deinit(allocator);
    const b_prefixed = (try scorer.score(prefix, prefix, 0, b_prefix, b_prefix, word_prefix.len, boost_options)).?;
    defer b_prefixed.deinit(allocator);
    try std.testing.expect(a_prefixed.score < b_prefixed.score);

    const no_boost = filters.FuzzyScoreOptions{ .boost_full_match = false, .first_match_can_be_weak = true };
    const a_flat = (try scorer.score(prefix, prefix, 0, a, a, 0, no_boost)).?;
    defer a_flat.deinit(allocator);
    const b_flat = (try scorer.score(prefix, prefix, 0, b, b, 0, no_boost)).?;
    defer b_flat.deinit(allocator);
    try std.testing.expectEqual(a_flat.score, b_flat.score);
}

test "List highlight filter #66923" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "foo", "barbarbarbarbarbarbarbarbarbarbarbarbarbarbarbar_foo", "barbarbarbarbarbarbarbarbarbarbarbarbarbarbarbar_^f^o^o", .{});
}

fn assertGraceful(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    word: []const u8,
    decorated_word: []const u8,
    aggressive: bool,
) !void {
    const pattern_low = try lower(allocator, pattern);
    defer allocator.free(pattern_low);
    const word_low = try lower(allocator, word);
    defer allocator.free(word_low);
    const value = if (aggressive)
        try filters.fuzzyScoreGracefulAggressive(allocator, pattern, pattern_low, 0, word, word_low, 0, .{})
    else
        try filters.fuzzyScoreGraceful(allocator, pattern, pattern_low, 0, word, word_low, 0, .{});
    try std.testing.expect(value != null);
    const score_value = value.?;
    defer score_value.deinit(allocator);
    const matches = try filters.createScorerMatches(allocator, score_value);
    defer allocator.free(matches);

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(allocator);
    var position: usize = 0;
    for (matches) |match| {
        try actual.appendSlice(allocator, word[position..match.start]);
        var index = match.start;
        while (index < match.end) : (index += 1) {
            try actual.append(allocator, '^');
            try actual.append(allocator, word[index]);
        }
        position = match.end;
    }
    try actual.appendSlice(allocator, word[position..]);
    try std.testing.expectEqualStrings(decorated_word, actual.items);
}

test "fuzzyScoreGraceful permutations" {
    const allocator = std.testing.allocator;
    try assertGraceful(allocator, "rlut", "result", "^res^u^l^t", false);
    try assertGraceful(allocator, "cno", "console", "^co^ns^ole", false);
    try assertGraceful(allocator, "cno", "console", "^c^o^nsole", true);
    try assertGraceful(allocator, "cno", "co_new", "^c^o_^new", false);
    try assertGraceful(allocator, "cno", "co_new", "^c^o_^new", true);
}

test "fuzzyScore issue #26423" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "baba", "abababab", null, .{});
    try assertMatches(allocator, "fsfsfs", "dsafdsafdsafdsafdsafdsafdsafasdfdsa", null, .{});
    try assertMatches(allocator, "fsfsfsfsfsfsfsf", "dsafdsafdsafdsafdsafdsafdsafasdfdsafdsafdsafdsafdsfdsafdsfdfdfasdnfdsajfndsjnafjndsajlknfdsa", null, .{});
}

test "fuzzyScore #26995 and separator-only #79558" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "f", ":Foo", ":^Foo", .{});
    try assertMatches(allocator, "f", ":foo", ":^foo", .{});
    try assertMatches(allocator, ".", "foo.bar", "foo^.bar", .{});
}

test "fuzzyScore #26511 does not crash on long patterns" {
    const allocator = std.testing.allocator;
    var word: [122]u8 = undefined;
    @memset(&word, 'a');
    var pattern: [119]u8 = undefined;
    @memset(&pattern, 'a');
    var scorer = try filters.FuzzyScorer.init(allocator);
    defer scorer.deinit();
    const value = try scorer.score(&pattern, &pattern, 0, &word, &word, 0, .{});
    if (value) |score| score.deinit(allocator);
}

fn assertMatchesAt(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    word: []const u8,
    decorated_word: ?[]const u8,
    pattern_pos: usize,
    word_pos: usize,
    options: filters.FuzzyScoreOptions,
) !void {
    var scorer = try filters.FuzzyScorer.init(allocator);
    defer scorer.deinit();
    const pattern_low = try lower(allocator, pattern);
    defer allocator.free(pattern_low);
    const word_low = try lower(allocator, word);
    defer allocator.free(word_low);
    const value = try scorer.score(pattern, pattern_low, pattern_pos, word, word_low, word_pos, options);
    if (decorated_word == null) {
        try std.testing.expect(value == null);
        return;
    }
    const score_value = value.?;
    defer score_value.deinit(allocator);
    const matches = try filters.createScorerMatches(allocator, score_value);
    defer allocator.free(matches);

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(allocator);
    var position: usize = 0;
    for (matches) |match| {
        try actual.appendSlice(allocator, word[position..match.start]);
        var index = match.start;
        while (index < match.end) : (index += 1) {
            try actual.append(allocator, '^');
            try actual.append(allocator, word[index]);
        }
        position = match.end;
    }
    try actual.appendSlice(allocator, word[position..]);
    try std.testing.expectEqualStrings(decorated_word.?, actual.items);
}

test "pattern position and #26096" {
    const allocator = std.testing.allocator;
    try assertMatchesAt(allocator, "  ", "  group", null, 2, 0, .{});
    try assertMatchesAt(allocator, "  g", "  group", "  ^group", 2, 0, .{});
    try assertMatchesAt(allocator, "g", "  group", "  ^group", 0, 0, .{});
    try assertMatchesAt(allocator, "g g", "  groupGroup", null, 0, 0, .{});
    try assertMatchesAt(allocator, "g g", "  group Group", "  ^group^ ^Group", 0, 0, .{});
    try assertMatchesAt(allocator, " g g", "  group Group", "  ^group^ ^Group", 1, 0, .{});
    try assertMatchesAt(allocator, "zz", "zzGroup", "^z^zGroup", 0, 0, .{});
    try assertMatchesAt(allocator, "zzg", "zzGroup", "^z^z^Group", 0, 0, .{});
    try assertMatchesAt(allocator, "g", "zzGroup", "zz^Group", 0, 0, .{});
}

test "pattern position #79815" {
    const allocator = std.testing.allocator;
    try assertMatchesAt(allocator, "p", "prop", "^prop", 0, 0, .{});
    try assertMatchesAt(allocator, ":p", "prop", "^prop", 1, 0, .{});
    try assertMatchesAt(allocator, ":p", "prop", null, 2, 0, .{});
    try assertMatchesAt(allocator, ":p", "proP", "pro^P", 1, 1, .{});
    try assertMatchesAt(allocator, ":p", "aprop", "a^prop", 1, 0, .{ .first_match_can_be_weak = true });
    try assertMatchesAt(allocator, ":p", "aprop", null, 1, 0, .{ .first_match_can_be_weak = false });
}

test "HTML closing tag proposal filtered out #38880" {
    const allocator = std.testing.allocator;
    try assertMatchesAt(allocator, "\t\t<", "\t\t</body>", "^\t^\t^</body>", 0, 0, .{});
    try assertMatchesAt(allocator, "\t\t<", "\t\t</body>", "\t\t^</body>", 2, 0, .{});
    try assertMatchesAt(allocator, "\t<", "\t</body>", "\t^</body>", 1, 0, .{});
}

test "highlighting regressions #113404, #85826, #147423" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "di", "✨div classname=\"\"></div>", "✨^d^iv classname=\"\"></div>", .{});
    try assertMatches(allocator, "di", "adiv classname=\"\"></div>", "adiv classname=\"\"></^d^iv>", .{});

    try assertMatches(allocator, "SemanticTokens", "SemanticTokensEdits", "^S^e^m^a^n^t^i^c^T^o^k^e^n^sEdits", .{});
    try assertGraceful(allocator, "SemanticTokens", "SemanticTokensEdits", "^S^e^m^a^n^t^i^c^T^o^k^e^n^sEdits", true);

    try assertMatches(allocator, "i", "machine/{id}", "machine/{^id}", .{});
    try assertMatches(allocator, "ok", "obobobf{ok}/user", "^obobobf{o^k}/user", .{});
}

fn assertAnyScore(allocator: std.mem.Allocator, pattern: []const u8, word: []const u8, decorated_word: []const u8) !void {
    const pattern_low = try lower(allocator, pattern);
    defer allocator.free(pattern_low);
    const word_low = try lower(allocator, word);
    defer allocator.free(word_low);
    const value = try filters.anyScore(allocator, pattern, pattern_low, 0, word, word_low, 0);
    defer value.deinit(allocator);
    const matches = try filters.createScorerMatches(allocator, value);
    defer allocator.free(matches);
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(allocator);
    var position: usize = 0;
    for (matches) |match| {
        try actual.appendSlice(allocator, word[position..match.start]);
        var index = match.start;
        while (index < match.end) : (index += 1) {
            try actual.append(allocator, '^');
            try actual.append(allocator, word[index]);
        }
        position = match.end;
    }
    try actual.appendSlice(allocator, word[position..]);
    try std.testing.expectEqualStrings(decorated_word, actual.items);
}

test "IntelliSense completion highlighting #115250" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "lo", "log", "^l^og", .{});
    try assertAnyScore(allocator, ".lo", "log", "^l^og");
    try assertAnyScore(allocator, ".", "log", "log");
}

test "truncated filter text #74133" {
    const allocator = std.testing.allocator;
    try assertMatches(allocator, "foo", "ffffffffffffffffffffffffffffbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbar_foo", "ffffffffffffffffffffffffffffbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbar_^f^o^o", .{});
    try assertMatches(allocator, "Aoo", "Affffffffffffffffffffffffffffbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbar_foo", "^Affffffffffffffffffffffffffffbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbar_f^o^o", .{});
    try assertMatches(allocator, "foo", "Gffffffffffffffffffffffffffffbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbarbar_foo", null, .{});
}

test "Go to Symbol #84787" {
    const allocator = std.testing.allocator;
    var scorer = try filters.FuzzyScorer.init(allocator);
    defer scorer.deinit();
    const value = try scorer.score(":get", ":get", 1, "get", "get", 0, .{ .first_match_can_be_weak = true, .boost_full_match = true });
    if (value) |score| score.deinit(allocator) else return error.TestUnexpectedResult;
}
