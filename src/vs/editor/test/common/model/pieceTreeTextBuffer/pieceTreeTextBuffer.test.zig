// Port of `src/vs/editor/test/common/model/pieceTreeTextBuffer/pieceTreeTextBuffer.test.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const PB = @import("../../../../common/model/pieceTreeTextBuffer/pieceTreeBase.zig");
const PieceTreeBase = PB.PieceTreeBase;
const StringBuffer = PB.StringBuffer;
const PieceTreeSnapshot = PB.PieceTreeSnapshot;
const PieceTreeTextBuffer = @import("../../../../common/model/pieceTreeTextBuffer/pieceTreeTextBuffer.zig").PieceTreeTextBuffer;
const PieceTreeBufferBuilder = @import("../../../../common/model/pieceTreeTextBuffer/pieceTreeTextBufferBuilder.zig").PieceTreeBufferBuilder;
const rbt = @import("../../../../common/model/pieceTreeTextBuffer/rbTreeBase.zig");
const SENTINEL = rbt.SENTINEL;
const TreeNode = rbt.TreeNode;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const Model = @import("../../../../common/model.zig");
const SearchData = Model.SearchData;
const FindMatch = Model.FindMatch;
const WordCharacterClassifier = @import("../../../../common/core/wordCharacterClassifier.zig").WordCharacterClassifier;
const String = @import("../../../../../base/common/strings.zig").String;
const TestModel = @import("../../port/testSupport.zig").TestModel;
const RegExp = @import("regexp").RegExp;
const re = @import("regexp");

fn trimLineFeed(text: []const u8) []const u8 {
    if (text.len == 0) return text;
    if (text.len == 1) {
        if (text[0] == '\n' or text[0] == '\r') return "";
        return text;
    }
    if (text[text.len - 1] == '\n') {
        if (text[text.len - 2] == '\r') return text[0 .. text.len - 2];
        return text[0 .. text.len - 1];
    }
    if (text[text.len - 1] == '\r') {
        return text[0 .. text.len - 1];
    }
    return text;
}

fn splitLines(allocator: Allocator, text: []const u8) !ArrayList(std.ArrayList(u8)) {
    var result: ArrayList(std.ArrayList(u8)) = .empty;
    errdefer {
        for (result.items) |*l| l.deinit(allocator);
        result.deinit(allocator);
    }
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\r') {
            try result.append(allocator, line);
            line = .empty;
            i += 1;
            if (i < text.len and text[i] == '\n') i += 1;
        } else if (text[i] == '\n') {
            try result.append(allocator, line);
            line = .empty;
            i += 1;
        } else {
            try line.append(allocator, text[i]);
            i += 1;
        }
    }
    try result.append(allocator, line);
    return result;
}

fn freeSplitLines(allocator: Allocator, lines: *ArrayList(std.ArrayList(u8))) void {
    for (lines.items) |*l| l.deinit(allocator);
    lines.deinit(allocator);
}

fn createTextBuffer(allocator: Allocator, chunks: []const []const u8, normalize_eol: bool) !PieceTreeTextBuffer {
    var builder = PieceTreeBufferBuilder.init(allocator);
    defer builder.deinit();
    for (chunks) |chunk| {
        try builder.acceptChunk(chunk);
    }
    var factory = try builder.finish(normalize_eol);
    defer factory.deinit();
    return try factory.create(.LF);
}

fn depth(n: *const TreeNode) !usize {
    if (n == SENTINEL) return 1;
    const dl = try depth(n.left);
    const dr = try depth(n.right);
    try std.testing.expectEqual(dl, dr);
    return (if (n.color == .black) @as(usize, 1) else 0) + dl;
}

const ValidNodeTotals = struct {
    size: usize,
    lf_cnt: usize,
};

fn assertValidNode(n: *const TreeNode) !ValidNodeTotals {
    if (n == SENTINEL) {
        return .{ .size = 0, .lf_cnt = 0 };
    }

    const l = n.left;
    const r = n.right;

    if (n.color == .red) {
        try std.testing.expectEqual(rbt.NodeColor.black, l.color);
        try std.testing.expectEqual(rbt.NodeColor.black, r.color);
    }

    const actualLeft = try assertValidNode(l);
    try std.testing.expectEqual(actualLeft.lf_cnt, n.lf_left);
    try std.testing.expectEqual(actualLeft.size, n.size_left);
    const actualRight = try assertValidNode(r);

    return .{
        .size = n.size_left + n.piece.length + actualRight.size,
        .lf_cnt = n.lf_left + n.piece.lineFeedCnt + actualRight.lf_cnt,
    };
}

fn assertTreeInvariants(T: *const PieceTreeBase) !void {
    try std.testing.expectEqual(rbt.NodeColor.black, SENTINEL.color);
    try std.testing.expectEqual(SENTINEL, SENTINEL.parent);
    try std.testing.expectEqual(SENTINEL, SENTINEL.left);
    try std.testing.expectEqual(SENTINEL, SENTINEL.right);
    try std.testing.expectEqual(@as(usize, 0), SENTINEL.size_left);
    try std.testing.expectEqual(@as(usize, 0), SENTINEL.lf_left);

    if (T.root == SENTINEL) {
        try std.testing.expectEqual(@as(usize, 0), T.getLength());
        try std.testing.expectEqual(@as(usize, 1), T.getLineCount());
        return;
    }
    try std.testing.expectEqual(rbt.NodeColor.black, T.root.color);
    try std.testing.expectEqual(try depth(T.root.left), try depth(T.root.right));
    const totals = try assertValidNode(T.root);
    try std.testing.expectEqual(totals.size, T.getLength());
    try std.testing.expectEqual(totals.lf_cnt + 1, T.getLineCount());
}

fn testLinesContent(allocator: Allocator, str: []const u8, pieceTable: *PieceTreeBase) !void {
    var lines = try splitLines(allocator, str);
    defer freeSplitLines(allocator, &lines);

    try std.testing.expectEqual(lines.items.len, pieceTable.getLineCount());

    var raw = try pieceTable.getLinesRawContent();
    defer raw.deinit(allocator);
    try std.testing.expectEqualStrings(str, raw.items);

    var got_lines = try pieceTable.getLinesContent();
    defer {
        for (got_lines.items) |l| l.deinit();
        got_lines.deinit(allocator);
    }
    try std.testing.expectEqual(lines.items.len, got_lines.items.len);

    for (lines.items, 0..) |want, i| {
        try std.testing.expectEqualStrings(want.items, got_lines.items[i].items);

        const lc = try pieceTable.getLineContent(i + 1);
        defer lc.deinit();
        try std.testing.expectEqualStrings(want.items, lc.items);

        const range = Range.init(i + 1, 1, i + 1, want.items.len + (if (i == lines.items.len - 1) @as(usize, 1) else 2));
        const val = try pieceTable.getValueInRange(range, null);
        defer val.deinit();
        try std.testing.expectEqualStrings(want.items, trimLineFeed(val.items));
    }
}

fn testLineStarts(allocator: Allocator, str: []const u8, pieceTable: *const PieceTreeBase) !void {
    var lineStarts: std.ArrayList(usize) = .empty;
    defer lineStarts.deinit(allocator);
    try lineStarts.append(allocator, 0);

    var i: usize = 0;
    while (i < str.len) {
        if (str[i] == '\r') {
            if (i + 1 < str.len and str[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
            try lineStarts.append(allocator, i);
        } else if (str[i] == '\n') {
            i += 1;
            try lineStarts.append(allocator, i);
        } else {
            i += 1;
        }
    }

    for (lineStarts.items, 0..) |start_off, idx| {
        try std.testing.expectEqual(Position.init(idx + 1, 1), pieceTable.getPositionAt(start_off));
        try std.testing.expectEqual(start_off, pieceTable.getOffsetAt(idx + 1, 1));
    }

    for (1..lineStarts.items.len) |idx| {
        const off = lineStarts.items[idx] - 1;
        const pos = pieceTable.getPositionAt(off);
        try std.testing.expectEqual(off, pieceTable.getOffsetAt(pos.lineNumber, pos.column));
    }
}

fn refInsert(allocator: Allocator, ref: *std.ArrayList(u8), offset: usize, text: []const u8) !void {
    try ref.insertSlice(allocator, offset, text);
}

fn refDelete(allocator: Allocator, ref: *std.ArrayList(u8), offset: usize, cnt: usize) !void {
    try ref.replaceRange(allocator, offset, cnt, &.{});
}

fn getValueInSnapshot(allocator: Allocator, snapshot: *PieceTreeSnapshot) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (snapshot.read()) |chunk| {
        try out.appendSlice(allocator, chunk);
    }
    return out;
}

// #region inserts and deletes

test "piece tree: basic insert/delete" {
    const allocator = std.testing.allocator;
    var tb = try createTextBuffer(allocator, &.{"This is a document with some text."}, true);
    defer tb.deinit();
    const pt = tb.getPieceTree();

    try pt.insert(34, "This is some more text to insert at offset 34.", false);
    {
        var raw = try pt.getLinesRawContent();
        defer raw.deinit(allocator);
        try std.testing.expectEqualStrings(
            "This is a document with some text.This is some more text to insert at offset 34.",
            raw.items,
        );
    }
    try pt.delete(42, 5);
    {
        var raw = try pt.getLinesRawContent();
        defer raw.deinit(allocator);
        try std.testing.expectEqualStrings(
            "This is a document with some text.This is more text to insert at offset 34.",
            raw.items,
        );
    }
    try assertTreeInvariants(pt);
}

test "piece tree: more inserts and deletes" {
    const allocator = std.testing.allocator;
    {
        var tb = try createTextBuffer(allocator, &.{""}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.insert(0, "AAA", false);
        try pt.insert(0, "BBB", false);
        try pt.insert(6, "CCC", false);
        try pt.insert(5, "DDD", false);
        var raw = try pt.getLinesRawContent();
        defer raw.deinit(allocator);
        try std.testing.expectEqualStrings("BBBAADDDACCC", raw.items);
        try assertTreeInvariants(pt);
    }
    {
        var tb = try createTextBuffer(allocator, &.{"012345678"}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.delete(8, 1);
        try pt.delete(0, 1);
        try pt.delete(5, 1);
        try pt.delete(5, 1);
        try pt.delete(0, 5);
        var raw = try pt.getLinesRawContent();
        defer raw.deinit(allocator);
        try std.testing.expectEqualStrings("", raw.items);
        try assertTreeInvariants(pt);
    }
}

test "piece tree: random insert/delete bugs 1-5 with CR" {
    const allocator = std.testing.allocator;
    const Op = union(enum) {
        ins: struct { off: usize, text: []const u8 },
        del: struct { off: usize, cnt: usize },
    };
    const SuiteCase = struct {
        seed: []const u8,
        ops: []const Op,
    };
    const cases = [_]SuiteCase{
        // random delete 3
        .{
            .seed = "",
            .ops = &.{
                .{ .ins = .{ .off = 0, .text = "PqM" } },
                .{ .del = .{ .off = 1, .cnt = 2 } },
                .{ .ins = .{ .off = 1, .text = "zLc" } },
                .{ .ins = .{ .off = 0, .text = "MEX" } },
                .{ .ins = .{ .off = 0, .text = "jZh" } },
                .{ .ins = .{ .off = 8, .text = "GwQ" } },
                .{ .del = .{ .off = 5, .cnt = 6 } },
                .{ .ins = .{ .off = 4, .text = "ktw" } },
                .{ .ins = .{ .off = 5, .text = "GVu" } },
                .{ .ins = .{ .off = 9, .text = "jdm" } },
                .{ .ins = .{ .off = 15, .text = "na\n" } },
                .{ .del = .{ .off = 5, .cnt = 8 } },
                .{ .del = .{ .off = 3, .cnt = 4 } },
            },
        },
        // random insert/delete \r bug 1
        .{
            .seed = "a",
            .ops = &.{
                .{ .del = .{ .off = 0, .cnt = 1 } },
                .{ .ins = .{ .off = 0, .text = "\r\r\n\n" } },
                .{ .del = .{ .off = 3, .cnt = 1 } },
                .{ .ins = .{ .off = 2, .text = "\n\n\ra" } },
                .{ .del = .{ .off = 4, .cnt = 3 } },
                .{ .ins = .{ .off = 2, .text = "\na\r\r" } },
                .{ .ins = .{ .off = 6, .text = "\ra\n\n" } },
                .{ .ins = .{ .off = 0, .text = "aa\n\n" } },
                .{ .ins = .{ .off = 5, .text = "\n\na\r" } },
            },
        },
        // random insert/delete \r bug 2
        .{
            .seed = "a",
            .ops = &.{
                .{ .ins = .{ .off = 1, .text = "\naa\r" } },
                .{ .del = .{ .off = 0, .cnt = 4 } },
                .{ .ins = .{ .off = 1, .text = "\r\r\na" } },
                .{ .ins = .{ .off = 2, .text = "\n\r\ra" } },
                .{ .del = .{ .off = 4, .cnt = 1 } },
                .{ .ins = .{ .off = 8, .text = "\r\n\r\r" } },
                .{ .ins = .{ .off = 7, .text = "\n\n\na" } },
                .{ .ins = .{ .off = 13, .text = "a\n\na" } },
                .{ .del = .{ .off = 17, .cnt = 3 } },
                .{ .ins = .{ .off = 2, .text = "a\ra\n" } },
            },
        },
        // random insert/delete \r bug 3
        .{
            .seed = "a",
            .ops = &.{
                .{ .ins = .{ .off = 0, .text = "\r\na\r" } },
                .{ .del = .{ .off = 2, .cnt = 3 } },
                .{ .ins = .{ .off = 2, .text = "a\r\n\r" } },
                .{ .del = .{ .off = 4, .cnt = 2 } },
                .{ .ins = .{ .off = 4, .text = "a\n\r\n" } },
                .{ .ins = .{ .off = 1, .text = "aa\n\r" } },
                .{ .ins = .{ .off = 7, .text = "\na\r\n" } },
                .{ .ins = .{ .off = 5, .text = "\n\na\r" } },
                .{ .ins = .{ .off = 10, .text = "\r\r\n\r" } },
                .{ .del = .{ .off = 21, .cnt = 3 } },
            },
        },
        // random insert/delete \r bug 5
        .{
            .seed = "",
            .ops = &.{
                .{ .ins = .{ .off = 0, .text = "\n\n\n\r" } },
                .{ .ins = .{ .off = 1, .text = "\n\n\n\r" } },
                .{ .ins = .{ .off = 2, .text = "\n\r\r\r" } },
                .{ .ins = .{ .off = 8, .text = "\n\r\n\r" } },
                .{ .del = .{ .off = 5, .cnt = 2 } },
                .{ .ins = .{ .off = 4, .text = "\n\r\r\r" } },
                .{ .ins = .{ .off = 8, .text = "\n\n\n\r" } },
                .{ .del = .{ .off = 0, .cnt = 7 } },
                .{ .ins = .{ .off = 1, .text = "\r\n\r\r" } },
                .{ .ins = .{ .off = 15, .text = "\n\r\r\r" } },
            },
        },
    };

    for (cases) |c| {
        var tb = try createTextBuffer(allocator, &.{c.seed}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();

        var ref: std.ArrayList(u8) = .empty;
        defer ref.deinit(allocator);
        try ref.appendSlice(allocator, c.seed);

        for (c.ops) |op| {
            switch (op) {
                .ins => |ins| {
                    try pt.insert(ins.off, ins.text, false);
                    try refInsert(allocator, &ref, ins.off, ins.text);
                },
                .del => |del| {
                    try pt.delete(del.off, del.cnt);
                    try refDelete(allocator, &ref, del.off, del.cnt);
                },
            }
        }

        try testLinesContent(allocator, ref.items, pt);
        try testLineStarts(allocator, ref.items, pt);
        try assertTreeInvariants(pt);
    }
}

// #endregion

// #region prefix sum for line feed

test "piece tree prefix sum: basic, append, insert, delete, add+delete" {
    const allocator = std.testing.allocator;
    {
        var tb = try createTextBuffer(allocator, &.{"1\n2\n3\n4"}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();

        try std.testing.expectEqual(@as(usize, 4), pt.getLineCount());
        try std.testing.expectEqual(Position.init(1, 1), pt.getPositionAt(0));
        try std.testing.expectEqual(Position.init(1, 2), pt.getPositionAt(1));
        try std.testing.expectEqual(Position.init(2, 1), pt.getPositionAt(2));
        try std.testing.expectEqual(Position.init(2, 2), pt.getPositionAt(3));
        try std.testing.expectEqual(Position.init(3, 1), pt.getPositionAt(4));
        try std.testing.expectEqual(Position.init(3, 2), pt.getPositionAt(5));
        try std.testing.expectEqual(Position.init(4, 1), pt.getPositionAt(6));

        try std.testing.expectEqual(@as(usize, 0), pt.getOffsetAt(1, 1));
        try std.testing.expectEqual(@as(usize, 1), pt.getOffsetAt(1, 2));
        try std.testing.expectEqual(@as(usize, 2), pt.getOffsetAt(2, 1));
        try std.testing.expectEqual(@as(usize, 3), pt.getOffsetAt(2, 2));
        try std.testing.expectEqual(@as(usize, 4), pt.getOffsetAt(3, 1));
        try std.testing.expectEqual(@as(usize, 5), pt.getOffsetAt(3, 2));
        try std.testing.expectEqual(@as(usize, 6), pt.getOffsetAt(4, 1));
        try assertTreeInvariants(pt);
    }
    {
        var tb = try createTextBuffer(allocator, &.{"a\nb\nc\nde"}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.insert(8, "fh\ni\njk", false);
        try pt.delete(7, 2);

        try testLinesContent(allocator, "a\nb\nc\ndh\ni\njk", pt);
        try testLineStarts(allocator, "a\nb\nc\ndh\ni\njk", pt);
        try assertTreeInvariants(pt);
    }
}

test "piece tree prefix sum: delete random bug 1 and rb tree bugs 1-3" {
    const allocator = std.testing.allocator;
    {
        var tb = try createTextBuffer(allocator, &.{""}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.insert(0, "ba\na\nca\nba\ncbab\ncaa ", false);
        try pt.insert(13, "cca\naabb\ncac\nccc\nab ", false);
        try pt.delete(5, 8);
        try pt.delete(30, 2);
        try pt.insert(24, "cbbacccbac\nbaaab\n\nc ", false);
        try pt.delete(29, 3);
        try pt.delete(23, 9);
        try pt.delete(21, 5);
        try pt.delete(30, 3);
        try pt.insert(3, "cb\nac\nc\n\nacc\nbb\nb\nc ", false);
        try pt.delete(19, 5);
        try pt.insert(18, "\nbb\n\nacbc\ncbb\nc\nbb\n ", false);
        try pt.insert(65, "cbccbac\nbc\n\nccabba\n ", false);
        try pt.insert(77, "a\ncacb\n\nac\n\n\n\n\nabab ", false);
        try pt.delete(30, 9);
        try pt.insert(45, "b\n\nc\nba\n\nbbbba\n\naa\n ", false);
        try pt.insert(82, "ab\nbb\ncabacab\ncbc\na ", false);
        try pt.delete(123, 9);
        try pt.delete(71, 2);
        try pt.insert(33, "acaa\nacb\n\naa\n\nc\n\n\n\n ", false);

        var raw = try pt.getLinesRawContent();
        defer raw.deinit(allocator);
        try testLineStarts(allocator, raw.items, pt);
        try assertTreeInvariants(pt);
    }
    {
        var tb = try createTextBuffer(allocator, &.{""}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        var ref: std.ArrayList(u8) = .empty;
        defer ref.deinit(allocator);

        try pt.insert(0, "YXXZ\n\nYY\n", false);
        try refInsert(allocator, &ref, 0, "YXXZ\n\nYY\n");
        try pt.delete(7, 2);
        try refDelete(allocator, &ref, 7, 2);
        try pt.delete(6, 1);
        try refDelete(allocator, &ref, 6, 1);
        try pt.delete(0, 5);
        try refDelete(allocator, &ref, 0, 5);
        try pt.insert(0, "ZXYY\nX\nZ\n", false);
        try refInsert(allocator, &ref, 0, "ZXYY\nX\nZ\n");
        try pt.insert(10, "\nXY\nYXYXY", false);
        try refInsert(allocator, &ref, 10, "\nXY\nYXYXY");
        try pt.insert(8, "YZXY\nZ\nYX", false);
        try refInsert(allocator, &ref, 8, "YZXY\nZ\nYX");
        try pt.insert(12, "XX\nXXYXYZ", false);
        try refInsert(allocator, &ref, 12, "XX\nXXYXYZ");
        try pt.delete(0, 4);
        try refDelete(allocator, &ref, 0, 4);
        try pt.delete(30, 3);
        try refDelete(allocator, &ref, 30, 3);

        try testLinesContent(allocator, ref.items, pt);
        try testLineStarts(allocator, ref.items, pt);
        try assertTreeInvariants(pt);
    }
}

// #endregion

// #region get text in range & CRLF

test "piece tree: getContentInRange and getLineRawContent" {
    const allocator = std.testing.allocator;
    var tb = try createTextBuffer(allocator, &.{"a\nb\nc\nde"}, true);
    defer tb.deinit();
    const pt = tb.getPieceTree();
    try pt.insert(8, "fh\ni\njk", false);
    try pt.delete(7, 2);

    const expected = [_][]const u8{ "a\n", "b\n", "c\n", "dh\n", "i\n", "jk" };
    for (expected, 1..) |want, line_no| {
        const raw = try pt.getLineRawContent(line_no, 0);
        defer raw.deinit();
        try std.testing.expectEqualStrings(want, raw.items);
        const val = try pt.getValueInRange(Range.init(line_no, 1, line_no, want.len + 1), null);
        defer val.deinit();
        try std.testing.expectEqualStrings(want, val.items);
    }
    try assertTreeInvariants(pt);
}

test "piece tree CRLF: delete CR/CRLF and centralized lineStarts chunk bugs 1-4" {
    const allocator = std.testing.allocator;

    {
        var tb = try createTextBuffer(allocator, &.{""}, false);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.insert(0, "a\r\nb", false);
        try pt.delete(0, 2);
        try std.testing.expectEqual(@as(usize, 2), pt.getLineCount());
        try assertTreeInvariants(pt);
    }

    {
        var tb = try createTextBuffer(allocator, &.{"a\r\nb"}, false);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.delete(2, 2);
        try std.testing.expectEqual(@as(usize, 2), pt.getLineCount());
        try assertTreeInvariants(pt);
    }

    // random chunk bug 2
    {
        const seed = "\n\r\n\n\n\r\n\r\n\r\r\n\n\n\r\r\n\r\n";
        var tb = try createTextBuffer(allocator, &.{seed}, false);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        var ref: std.ArrayList(u8) = .empty;
        defer ref.deinit(allocator);
        try ref.appendSlice(allocator, seed);

        try pt.insert(16, "\r\n\r\r", false);
        try refInsert(allocator, &ref, 16, "\r\n\r\r");
        try pt.insert(13, "\n\n\r\r", false);
        try refInsert(allocator, &ref, 13, "\n\n\r\r");
        try pt.insert(19, "\n\n\r\n", false);
        try refInsert(allocator, &ref, 19, "\n\n\r\n");
        try pt.delete(5, 0);
        try pt.delete(11, 2);
        try refDelete(allocator, &ref, 11, 2);

        try testLinesContent(allocator, ref.items, pt);
        try testLineStarts(allocator, ref.items, pt);
        try assertTreeInvariants(pt);
    }

    // random chunk bug 3
    {
        const seed = "\r\n\n\n\n\n\n\r\n";
        var tb = try createTextBuffer(allocator, &.{seed}, false);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        var ref: std.ArrayList(u8) = .empty;
        defer ref.deinit(allocator);
        try ref.appendSlice(allocator, seed);

        try pt.insert(4, "\n\n\r\n\r\r\n\n\r", false);
        try refInsert(allocator, &ref, 4, "\n\n\r\n\r\r\n\n\r");
        try pt.delete(4, 4);
        try refDelete(allocator, &ref, 4, 4);
        try pt.insert(11, "\r\n\r\n\n\r\r\n\n", false);
        try refInsert(allocator, &ref, 11, "\r\n\r\n\n\r\r\n\n");
        try pt.delete(1, 2);
        try refDelete(allocator, &ref, 1, 2);

        try testLinesContent(allocator, ref.items, pt);
        try testLineStarts(allocator, ref.items, pt);
        try assertTreeInvariants(pt);
    }

    // splitting large change buffer
    {
        var tb = try createTextBuffer(allocator, &.{""}, false);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        var ref: std.ArrayList(u8) = .empty;
        defer ref.deinit(allocator);

        try pt.insert(0, "WUZ\nXVZY\n", false);
        try refInsert(allocator, &ref, 0, "WUZ\nXVZY\n");
        try pt.insert(8, "\r\r\nZXUWVW", false);
        try refInsert(allocator, &ref, 8, "\r\r\nZXUWVW");
        try pt.delete(10, 7);
        try refDelete(allocator, &ref, 10, 7);
        try pt.delete(10, 1);
        try refDelete(allocator, &ref, 10, 1);
        try pt.insert(4, "VX\r\r\nWZVZ", false);
        try refInsert(allocator, &ref, 4, "VX\r\r\nWZVZ");
        try pt.delete(11, 3);
        try refDelete(allocator, &ref, 11, 3);
        try pt.delete(12, 4);
        try refDelete(allocator, &ref, 12, 4);
        try pt.delete(8, 0);
        try pt.delete(10, 2);
        try refDelete(allocator, &ref, 10, 2);
        try pt.insert(0, "VZXXZYZX\r", false);
        try refInsert(allocator, &ref, 0, "VZXXZYZX\r");

        try testLinesContent(allocator, ref.items, pt);
        try testLineStarts(allocator, ref.items, pt);
        try assertTreeInvariants(pt);
    }
}

test "piece tree: deterministic random insert/delete over CR/LF alphabet with tree invariants" {
    const allocator = std.testing.allocator;
    const alphabet = "abcXYZ\r\n";
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rng = prng.random();

    var tb = try createTextBuffer(allocator, &.{""}, false);
    defer tb.deinit();
    const pt = tb.getPieceTree();
    var ref: std.ArrayList(u8) = .empty;
    defer ref.deinit(allocator);

    var step: usize = 0;
    while (step < 500) : (step += 1) {
        if (ref.items.len == 0 or rng.boolean()) {
            const offset = rng.uintLessThan(usize, ref.items.len + 1);
            var text: [8]u8 = undefined;
            const len = rng.uintLessThan(usize, 9);
            for (text[0..len]) |*ch| ch.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
            try pt.insert(offset, text[0..len], false);
            try refInsert(allocator, &ref, offset, text[0..len]);
        } else {
            const offset = rng.uintLessThan(usize, ref.items.len);
            const count = 1 + rng.uintLessThan(usize, @min(@as(usize, 8), ref.items.len - offset));
            try pt.delete(offset, count);
            try refDelete(allocator, &ref, offset, count);
        }
        try assertTreeInvariants(pt);
        if (step % 10 == 0) {
            try testLinesContent(allocator, ref.items, pt);
            try testLineStarts(allocator, ref.items, pt);
        }
    }
    try testLinesContent(allocator, ref.items, pt);
    try testLineStarts(allocator, ref.items, pt);
}

// #endregion

// #region buffer api

test "piece tree buffer api: equal ignores chunk boundaries" {
    const allocator = std.testing.allocator;
    var a = try createTextBuffer(allocator, &.{"abc"}, false);
    defer a.deinit();
    var b = try createTextBuffer(allocator, &.{ "ab", "c" }, false);
    defer b.deinit();
    var c = try createTextBuffer(allocator, &.{"abd"}, false);
    defer c.deinit();
    var d = try createTextBuffer(allocator, &.{"abcd"}, false);
    defer d.deinit();
    try std.testing.expect(try a.getPieceTree().equal(b.getPieceTree()));
    try std.testing.expect(!try a.getPieceTree().equal(c.getPieceTree()));
    try std.testing.expect(!try a.getPieceTree().equal(d.getPieceTree()));

    var e = try createTextBuffer(allocator, &.{ "ab", "cd", "e" }, false);
    defer e.deinit();
    var f = try createTextBuffer(allocator, &.{ "ab", "c", "de" }, false);
    defer f.deinit();
    try std.testing.expect(try e.getPieceTree().equal(f.getPieceTree()));

    var empty1 = try createTextBuffer(allocator, &.{""}, false);
    defer empty1.deinit();
    var empty2 = try createTextBuffer(allocator, &.{""}, false);
    defer empty2.deinit();
    try std.testing.expect(try empty1.getPieceTree().equal(empty2.getPieceTree()));

    var one = try createTextBuffer(allocator, &.{"a"}, false);
    defer one.deinit();
    try std.testing.expect(!try one.getPieceTree().equal(empty1.getPieceTree()));
}

test "piece tree buffer api: getNearestChunk follows edits" {
    const allocator = std.testing.allocator;
    var tb = try createTextBuffer(allocator, &.{"012345678"}, false);
    defer tb.deinit();
    const tree = tb.getPieceTree();
    try tree.insert(3, "ABC", false);
    var line = try tree.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("012ABC345678", line.items);
    try std.testing.expectEqualStrings("ABC", tree.getNearestChunk(3));
    try std.testing.expectEqualStrings("345678", tree.getNearestChunk(6));

    try tree.delete(9, 1);
    line.deinit();
    line = try tree.getLineContent(1);
    try std.testing.expectEqualStrings("012ABC34578", line.items);
    try std.testing.expectEqualStrings("345", tree.getNearestChunk(6));
    try std.testing.expectEqualStrings("78", tree.getNearestChunk(9));
}

test "piece tree buffer api: getLineCharCode issues #45735 and #47733" {
    const allocator = std.testing.allocator;
    const chunk_sets = [_][]const []const u8{
        &.{"LINE1\nline2"},
        &.{ "", "LINE1\n", "line2" },
    };
    const expected_first = "LINE1\n";
    const expected_second = "line2";
    for (chunk_sets) |chunks| {
        var tb = try createTextBuffer(allocator, chunks, true);
        defer tb.deinit();
        const tree = tb.getPieceTree();
        for (expected_first, 0..) |ch, i| {
            try std.testing.expectEqual(ch, tree.getLineCharCode(1, i));
        }
        for (expected_second, 0..) |ch, i| {
            try std.testing.expectEqual(ch, tree.getLineCharCode(2, i));
        }
    }
}

// #endregion

// #region search offset cache

test "piece tree search cache: render white space exception" {
    const allocator = std.testing.allocator;
    const seed = "class Name{\n\t\n\t\t\tget() {\n\n\t\t\t}\n\t\t}";
    var tb = try createTextBuffer(allocator, &.{seed}, true);
    defer tb.deinit();
    const pt = tb.getPieceTree();
    var ref: std.ArrayList(u8) = .empty;
    defer ref.deinit(allocator);
    try ref.appendSlice(allocator, seed);

    try pt.insert(12, "s", true);
    try refInsert(allocator, &ref, 12, "s");
    try pt.insert(13, "e", true);
    try refInsert(allocator, &ref, 13, "e");
    try pt.insert(14, "t", true);
    try refInsert(allocator, &ref, 14, "t");
    try pt.insert(15, "()", true);
    try refInsert(allocator, &ref, 15, "()");
    try pt.delete(16, 1);
    try refDelete(allocator, &ref, 16, 1);
    try pt.insert(17, "()", true);
    try refInsert(allocator, &ref, 17, "()");
    try pt.delete(18, 1);
    try refDelete(allocator, &ref, 18, 1);
    try pt.insert(18, "}", true);
    try refInsert(allocator, &ref, 18, "}");
    try pt.insert(12, "\n", true);
    try refInsert(allocator, &ref, 12, "\n");
    try pt.delete(12, 1);
    try refDelete(allocator, &ref, 12, 1);
    try pt.delete(18, 1);
    try refDelete(allocator, &ref, 18, 1);
    try pt.insert(18, "}", true);
    try refInsert(allocator, &ref, 18, "}");
    try pt.delete(17, 2);
    try refDelete(allocator, &ref, 17, 2);
    try pt.delete(16, 1);
    try refDelete(allocator, &ref, 16, 1);
    try pt.insert(16, ")", true);
    try refInsert(allocator, &ref, 16, ")");
    try pt.delete(15, 2);
    try refDelete(allocator, &ref, 15, 2);

    try testLinesContent(allocator, ref.items, pt);
    try assertTreeInvariants(pt);
}

test "piece tree search cache: EOL normalized inserts 1-4" {
    const allocator = std.testing.allocator;
    const Case = struct { seed: []const u8, off: usize };
    const cases = [_]Case{
        .{ .seed = "abc", .off = 3 },
        .{ .seed = "abc\n", .off = 4 },
        .{ .seed = "abc\n", .off = 2 },
        .{ .seed = "abc\n", .off = 3 },
    };
    for (cases) |c| {
        var tb = try createTextBuffer(allocator, &.{c.seed}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        var ref: std.ArrayList(u8) = .empty;
        defer ref.deinit(allocator);
        try ref.appendSlice(allocator, c.seed);

        try pt.insert(c.off, "def\nabc", true);
        try refInsert(allocator, &ref, c.off, "def\nabc");

        try testLineStarts(allocator, ref.items, pt);
        try testLinesContent(allocator, ref.items, pt);
        try assertTreeInvariants(pt);
    }
}

// #endregion

// #region snapshot

test "piece tree snapshot: bug #45564 and immutable snapshots 1-3" {
    const allocator = std.testing.allocator;

    // bug #45564
    {
        var tm = try TestModel.init(allocator, "\n", "plaintext");
        defer tm.deinit();
        var e1 = [_]Model.IdentifiedSingleEditOperation{.init(Range.init(2, 1, 2, 1), String.initBorrowed("!"))};
        _ = try tm.model.applyEdits(&e1, false);

        var snap = try tm.model._buffer.createSnapshot(false);
        defer snap.deinit();
        var snap1 = try tm.model._buffer.createSnapshot(false);
        defer snap1.deinit();

        var v0 = try getValueInSnapshot(allocator, &snap);
        defer v0.deinit(allocator);
        try std.testing.expectEqualStrings("\n!", v0.items);

        var e2 = [_]Model.IdentifiedSingleEditOperation{.init(Range.init(2, 1, 2, 2), String.Empty)};
        _ = try tm.model.applyEdits(&e2, false);
        var e3 = [_]Model.IdentifiedSingleEditOperation{.init(Range.init(2, 1, 2, 1), String.initBorrowed("!"))};
        _ = try tm.model.applyEdits(&e3, false);

        var v1 = try getValueInSnapshot(allocator, &snap1);
        defer v1.deinit(allocator);
        try std.testing.expectEqualStrings("\n!", v1.items);
    }

    // immutable snapshot 3: appending after snapshot must not mutate snapshot
    {
        var tm = try TestModel.init(allocator, "abc\ndef", "plaintext");
        defer tm.deinit();
        var e1 = [_]Model.IdentifiedSingleEditOperation{.init(Range.init(2, 4, 2, 4), String.initBorrowed("!"))};
        _ = try tm.model.applyEdits(&e1, false);

        var snap = try tm.model._buffer.createSnapshot(false);
        defer snap.deinit();

        var e2 = [_]Model.IdentifiedSingleEditOperation{.init(Range.init(2, 5, 2, 5), String.initBorrowed("!"))};
        _ = try tm.model.applyEdits(&e2, false);

        var snap_val = try getValueInSnapshot(allocator, &snap);
        defer snap_val.deinit(allocator);
        try std.testing.expectEqualStrings("abc\ndef!", snap_val.items);
    }
}

// #endregion

// #region chunk based search

test "piece tree chunk search: #45892 empty buffer, #45770 node boundary, middle search" {
    try re.initialize(null);
    defer re.uninitialize();
    const allocator = std.testing.allocator;

    // #45892 empty buffer
    {
        var tb = try createTextBuffer(allocator, &.{""}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.delete(0, 1);

        var regex = try RegExp.init("abc", .{});
        defer regex.deinit();
        var sep = try WordCharacterClassifier.init(allocator, ",./");
        defer sep.deinit();
        const sd = SearchData{ .wordSeparators = &sep, .regex = regex, .simpleSearch = "abc" };
        var matches = try tb.findMatchesLineByLine(Range.init(1, 1, 1, 1), sd, true, 1000);
        defer FindMatch.freeList(&matches, allocator);
        try std.testing.expectEqual(@as(usize, 0), matches.items.len);
    }

    // #45770 FindInNode should not cross node boundary (both regex and simpleSearch)
    {
        const text =
            "balabalababalabalababalabalaba\n" ++
            "balabalababalabalababalabalaba\n" ++
            "\n" ++
            "* [ ] task1\n" ++
            "* [x] task2 balabalaba\n" ++
            "* [ ] task 3";
        var tb = try createTextBuffer(allocator, &.{text}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        try pt.delete(0, 62);
        try pt.delete(16, 1);
        try pt.insert(16, " ", true);

        var regex = try RegExp.init("\\[", .{ .ignore_case = true });
        defer regex.deinit();
        var sep = try WordCharacterClassifier.init(allocator, ",./");
        defer sep.deinit();

        for ([_]bool{ true, false }) |capture| {
            const sd = SearchData{ .wordSeparators = &sep, .regex = regex, .simpleSearch = "[" };
            var matches = try pt.findMatchesLineByLine(Range.init(1, 1, 4, 13), sd, capture, 1000);
            defer FindMatch.freeList(&matches, allocator);
            try std.testing.expectEqual(@as(usize, 3), matches.items.len);
            try std.testing.expectEqual(Range.init(2, 3, 2, 4), matches.items[0].range);
            try std.testing.expectEqual(Range.init(3, 3, 3, 4), matches.items[1].range);
            try std.testing.expectEqual(Range.init(4, 3, 4, 4), matches.items[2].range);
        }
    }

    // searching from the middle
    {
        var tb = try createTextBuffer(allocator, &.{"def\ndbcabc"}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();
        var regex = try RegExp.init("a", .{ .ignore_case = true });
        defer regex.deinit();

        try pt.delete(4, 1);
        for ([_]bool{ true, false }) |capture| {
            const sd = SearchData{ .wordSeparators = null, .regex = regex, .simpleSearch = "a" };
            var matches = try pt.findMatchesLineByLine(Range.init(2, 3, 2, 6), sd, capture, 1000);
            defer FindMatch.freeList(&matches, allocator);
            try std.testing.expectEqual(@as(usize, 1), matches.items.len);
            try std.testing.expectEqual(Range.init(2, 3, 2, 4), matches.items[0].range);
        }

        try pt.delete(4, 1);
        for ([_]bool{ true, false }) |capture| {
            const sd = SearchData{ .wordSeparators = null, .regex = regex, .simpleSearch = "a" };
            var matches = try pt.findMatchesLineByLine(Range.init(2, 2, 2, 5), sd, capture, 1000);
            defer FindMatch.freeList(&matches, allocator);
            try std.testing.expectEqual(@as(usize, 1), matches.items.len);
            try std.testing.expectEqual(Range.init(2, 2, 2, 3), matches.items[0].range);
        }
    }
}

// #endregion

// #region regressions for optimized paths

test "piece tree regression: getLineLength across fragmented lines, cache hits, LF and CRLF" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "alpha\nbravo\ncharlie\ndelta", "alpha\r\nbravo\r\ncharlie\r\ndelta" }) |seed| {
        var tb = try createTextBuffer(allocator, &.{seed}, true);
        defer tb.deinit();
        const pt = tb.getPieceTree();

        // Populate search cache on line 2, then test cached and uncached getLineLength.
        const l2 = try pt.getLineContent(2);
        defer l2.deinit();
        try std.testing.expectEqual(@as(usize, 5), pt.getLineLength(1));
        try std.testing.expectEqual(@as(usize, 5), pt.getLineLength(2));
        try std.testing.expectEqual(@as(usize, 7), pt.getLineLength(3));
        try std.testing.expectEqual(@as(usize, 5), pt.getLineLength(4));

        // Fragment line 2 into 3 pieces (before + inserted + after).
        const off = pt.getOffsetAt(2, 3);
        try pt.insert(off, "XYZ", true);
        try std.testing.expectEqual(@as(usize, 5), pt.getLineLength(1));
        try std.testing.expectEqual(@as(usize, 8), pt.getLineLength(2));
        try std.testing.expectEqual(@as(usize, 7), pt.getLineLength(3));
        try std.testing.expectEqual(@as(usize, 5), pt.getLineLength(4));
        try assertTreeInvariants(pt);

        // Toggle EOL and verify again.
        try tb.setEOL(if (tb.getEOL() == .LF) .CRLF else .LF);
        try std.testing.expectEqual(@as(usize, 5), pt.getLineLength(1));
        try std.testing.expectEqual(@as(usize, 8), pt.getLineLength(2));
        try std.testing.expectEqual(@as(usize, 7), pt.getLineLength(3));
        try std.testing.expectEqual(@as(usize, 5), pt.getLineLength(4));
        try assertTreeInvariants(pt);
    }
}

test "piece tree regression: getCharacterCountInRange handles UTF-8 and malformed bytes" {
    const allocator = std.testing.allocator;
    var buffers = [_]StringBuffer{
        try StringBuffer.init(allocator, "a\xffb你好\n🚀end"),
    };
    var tb = try PieceTreeTextBuffer.init(allocator, &buffers, "", .LF, false, false, false, true);
    defer tb.deinit();

    // Line 1: 'a' (1), 0xff (1 non-continuation byte), 'b' (1), '你' (1), '好' (1) = 5
    // EOL LF = 1
    // Line 2: '🚀' (1), 'e' (1), 'n' (1), 'd' (1) = 4
    // Total = 10
    const cnt = try tb.getCharacterCountInRange(Range.init(1, 1, 2, 8), .TextDefined);
    try std.testing.expectEqual(@as(usize, 10), cnt);
}

test "piece tree regression: literal findMatchesLineByLine matches regex with wordSeparators" {
    try re.initialize(null);
    defer re.uninitialize();
    const allocator = std.testing.allocator;

    const text = "foo bar foo_bar (foo)\nfoobar foo\nbar foo.";
    var tb = try createTextBuffer(allocator, &.{text}, true);
    defer tb.deinit();
    const pt = tb.getPieceTree();
    // Split line 2 into multiple pieces
    try pt.insert(pt.getOffsetAt(2, 4), "baz ", true);

    var regex = try RegExp.init("foo", .{});
    defer regex.deinit();
    var sep = try WordCharacterClassifier.init(allocator, "()., ");
    defer sep.deinit();

    const simple_sd = SearchData{ .wordSeparators = &sep, .regex = regex, .simpleSearch = "foo" };
    const regex_sd = SearchData{ .wordSeparators = &sep, .regex = regex, .simpleSearch = null };

    const full = Range.init(1, 1, 3, pt.getLineLength(3) + 1);
    var m_simple = try pt.findMatchesLineByLine(full, simple_sd, false, 100);
    defer FindMatch.freeList(&m_simple, allocator);
    var m_regex = try pt.findMatchesLineByLine(full, regex_sd, false, 100);
    defer FindMatch.freeList(&m_regex, allocator);

    try std.testing.expectEqual(m_regex.items.len, m_simple.items.len);
    for (m_regex.items, m_simple.items) |want, got| {
        try std.testing.expectEqual(want.range, got.range);
    }
}

// #endregion
