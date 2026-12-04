// Port of `vscode-markdown-languageservice/src/test/folding.test.ts`.
//
// Native adaption: ranges come from the parser adapter token stream and keep
// the upstream zero-based, inclusive end-line convention.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const parser_adapter = @import("../../../parserAdapter.zig");
const TextDocument = @import("../types/textDocument.zig").TextDocument;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const folding_range = @import("../types/foldingRange.zig");
const FoldingRange = folding_range.FoldingRange;
const folding = @import("../languageFeatures/folding.zig");
const provide = folding.provide;

const Fixture = struct {
    doc: TextDocument,
    parsed: @import("../../../parserAdapter.zig").Parsed,
    toc: TableOfContents,

    fn init(allocator: Allocator, source: []const u8) !Fixture {
        var doc = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, source);
        errdefer doc.deinit();
        var parsed = try @import("../../../parserAdapter.zig").parse(allocator, &doc);
        errdefer parsed.deinit();
        const toc = try toc_mod.create(allocator, parsed.tokens, &doc);
        return .{ .doc = doc, .parsed = parsed, .toc = toc };
    }

    fn deinit(self: *Fixture) void {
        self.toc.deinit();
        self.parsed.deinit();
        self.doc.deinit();
    }

    fn folds(self: *Fixture, allocator: Allocator) ![]FoldingRange {
        return provide(allocator, self.parsed.tokens, &self.toc, &self.doc);
    }
};

fn expectFolds(actual: []const FoldingRange, expected: []const FoldingRange) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |a, e| {
        try testing.expectEqual(e.start_line, a.start_line);
        try testing.expectEqual(e.end_line, a.end_line);
        if (e.kind != null) try testing.expectEqual(e.kind, a.kind);
    }
}

test "folding: empty and headerless documents" {
    const allocator = testing.allocator;
    var empty = try Fixture.init(allocator, "");
    defer empty.deinit();
    const empty_folds = try empty.folds(allocator);
    defer allocator.free(empty_folds);
    try testing.expectEqual(@as(usize, 0), empty_folds.len);

    var plain = try Fixture.init(allocator, "a\n**b** afas\na#b\na\n");
    defer plain.deinit();
    const plain_folds = try plain.folds(allocator);
    defer allocator.free(plain_folds);
    try testing.expectEqual(@as(usize, 0), plain_folds.len);
}

test "folding: header ranges and blank-line trimming" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "a\n# b\nc\nd\n",
    );
    defer fixture.deinit();
    const folds = try fixture.folds(allocator);
    defer allocator.free(folds);
    try expectFolds(folds, &.{.{ .start_line = 1, .end_line = 3 }});

    var next = try Fixture.init(
        allocator,
        "\n# a\nx\n\n# b\ny\n",
    );
    defer next.deinit();
    const next_folds = try next.folds(allocator);
    defer allocator.free(next_folds);
    try expectFolds(next_folds, &.{
        .{ .start_line = 1, .end_line = 2 },
        .{ .start_line = 4, .end_line = 5 },
    });

    var multiple = try Fixture.init(
        allocator,
        "\n# a\nx\n\n\n\n# b\ny\n",
    );
    defer multiple.deinit();
    const multi_folds = try multiple.folds(allocator);
    defer allocator.free(multi_folds);
    try expectFolds(multi_folds, &.{
        .{ .start_line = 1, .end_line = 4 },
        .{ .start_line = 6, .end_line = 7 },
    });
}

test "folding: header folds do not collapse the following header" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "\n# a\nx\n# b\ny\n",
    );
    defer fixture.deinit();
    const folds = try fixture.folds(allocator);
    defer allocator.free(folds);
    try expectFolds(folds, &.{
        .{ .start_line = 1, .end_line = 2 },
        .{ .start_line = 3, .end_line = 4 },
    });
}

test "folding: lists leave one blank line before a sibling block" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "- a\n" ++
            "a\n" ++
            "\n" ++
            "\n" ++
            "b\n",
    );
    defer fixture.deinit();
    const folds = try fixture.folds(allocator);
    defer allocator.free(folds);
    try expectFolds(folds, &.{.{ .start_line = 0, .end_line = 2 }});
}

test "folding: setext heading sections and CRLF documents" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "Title\n" ++
            "===\n" ++
            "prose\n" ++
            "prose\n",
    );
    defer fixture.deinit();
    const folds = try fixture.folds(allocator);
    defer allocator.free(folds);
    try expectFolds(folds, &.{.{ .start_line = 0, .end_line = 3 }});

    var crlf = try Fixture.init(
        allocator,
        "# A\r\n" ++
            "prose\r\n" ++
            "## B\r\n" ++
            "prose\r\n",
    );
    defer crlf.deinit();
    const crlf_folds = try crlf.folds(allocator);
    defer allocator.free(crlf_folds);
    try expectFolds(crlf_folds, &.{
        .{ .start_line = 0, .end_line = 3 },
        .{ .start_line = 2, .end_line = 3 },
    });
}

test "folding: nested region markers" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "a\n" ++
            "<!-- #region -->\n" ++
            "b\n" ++
            "<!-- #region hello!-->\n" ++
            "b.a\n" ++
            "<!-- #endregion -->\n" ++
            "b\n" ++
            "<!-- #region: foo! -->\n" ++
            "b.b\n" ++
            "<!-- #endregion: foo -->\n" ++
            "b\n" ++
            "<!-- #endregion -->\n" ++
            "a\n",
    );
    defer fixture.deinit();
    const folds = try fixture.folds(allocator);
    defer allocator.free(folds);

    const expected = [_]FoldingRange{
        .{ .start_line = 1, .end_line = 11, .kind = .region },
        .{ .start_line = 3, .end_line = 5, .kind = .region },
        .{ .start_line = 7, .end_line = 9, .kind = .region },
    };
    // Upstream sorts the region test because regions are yielded in source
    // order; compare as an ordered multiset by start line.
    try testing.expectEqual(expected.len, folds.len);
    for (expected) |wanted| {
        var found = false;
        for (folds) |actual| {
            if (actual.start_line == wanted.start_line) {
                try testing.expectEqual(wanted.end_line, actual.end_line);
                try testing.expectEqual(wanted.kind, actual.kind);
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "folding: lists, fenced code, html, tables and blockquotes" {
    const allocator = testing.allocator;
    var list = try Fixture.init(allocator, "a\n- b\nc\nd\n");
    defer list.deinit();
    const list_folds = try list.folds(allocator);
    defer allocator.free(list_folds);
    try expectFolds(list_folds, &.{.{ .start_line = 1, .end_line = 3 }});

    var multi = try Fixture.init(allocator, "a\n- This list item\n  spans multiple\n  lines.\n");
    defer multi.deinit();
    const multi_folds = try multi.folds(allocator);
    defer allocator.free(multi_folds);
    try expectFolds(multi_folds, &.{.{ .start_line = 1, .end_line = 3 }});

    var fence = try Fixture.init(allocator, "~~~ts\na\n~~~\nb\n");
    defer fence.deinit();
    const fence_folds = try fence.folds(allocator);
    defer allocator.free(fence_folds);
    try expectFolds(fence_folds, &.{.{ .start_line = 0, .end_line = 2 }});

    var html = try Fixture.init(allocator, "x\n<div>\n\tfa\n</div>\n");
    defer html.deinit();
    const html_folds = try html.folds(allocator);
    defer allocator.free(html_folds);
    try expectFolds(html_folds, &.{.{ .start_line = 1, .end_line = 3 }});

    var comment = try Fixture.init(allocator, "x\n<!--\nfa\n-->\n");
    defer comment.deinit();
    const comment_folds = try comment.folds(allocator);
    defer allocator.free(comment_folds);
    try expectFolds(comment_folds, &.{.{ .start_line = 1, .end_line = 3, .kind = .comment }});

    var table = try Fixture.init(allocator, "| a | b |\n|---|---|\n| b | c |\n");
    defer table.deinit();
    const table_folds = try table.folds(allocator);
    defer allocator.free(table_folds);
    try expectFolds(table_folds, &.{.{ .start_line = 0, .end_line = 2 }});

    var quote = try Fixture.init(
        allocator,
        "a\n\n> b1\n> b1\n\n> b2\n\n> b3\nb3\n\nz\n",
    );
    defer quote.deinit();
    const quote_folds = try quote.folds(allocator);
    defer allocator.free(quote_folds);
    try expectFolds(quote_folds, &.{
        .{ .start_line = 2, .end_line = 3 },
        .{ .start_line = 7, .end_line = 8 },
    });
}
