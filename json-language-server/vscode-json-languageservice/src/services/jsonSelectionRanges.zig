// Port of `vscode-json-languageservice/src/services/jsonSelectionRanges.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const parser = @import("../parser/jsonParser.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const Position = types.Position;
const Range = types.Range;
const SelectionRange = types.SelectionRange;

pub fn getSelectionRanges(allocator: Allocator, document: *TextDocument, positions: []const Position, doc: *const parser.JSONDocument) Allocator.Error![]SelectionRange {
    var sc = jsonc.createScanner(allocator, document.getText(), true);
    defer sc.deinit();

    var out = try allocator.alloc(SelectionRange, positions.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*sr| sr.deinit(allocator);
        allocator.free(out);
    }

    for (positions, 0..) |pos, i| {
        out[i] = try getSelectionRange(allocator, document, pos, doc, &sc);
        built = i + 1;
    }
    return out;
}

fn getSelectionRange(allocator: Allocator, document: *TextDocument, position: Position, doc: *const parser.JSONDocument, sc: *jsonc.JSONScanner) Allocator.Error!SelectionRange {
    const offset = document.offsetAt(position);
    var node_opt = doc.getNodeFromOffset(offset, true);

    var result: std.ArrayListUnmanaged(Range) = .empty;
    defer result.deinit(allocator);

    while (node_opt) |node| {
        switch (node.type) {
            .string, .object, .array => {
                if (node.length >= 2) {
                    const c_start = node.offset + 1;
                    const c_end = node.offset + node.length - 1;
                    if (c_start < c_end and offset >= c_start and offset <= c_end) {
                        try result.append(allocator, newRange(document, c_start, c_end));
                    }
                }
                try result.append(allocator, newRange(document, node.offset, node.offset + node.length));
            },
            .number, .boolean, .null, .property => {
                try result.append(allocator, newRange(document, node.offset, node.offset + node.length));
            },
        }
        if (node.type == .property or (node.parent != null and node.parent.?.type == .array)) {
            if (getOffsetAfterNextToken(sc, node.offset + node.length, .CommaToken)) |after_comma| {
                try result.append(allocator, newRange(document, node.offset, after_comma));
            }
        }
        node_opt = node.parent;
    }

    if (result.items.len == 0) {
        return .{ .range = Range.create(position, position), .parent = null };
    }

    var current: ?*SelectionRange = null;
    errdefer if (current) |c| {
        c.deinit(allocator);
        allocator.destroy(c);
    };

    var idx = result.items.len;
    while (idx > 1) {
        idx -= 1;
        const sr = try allocator.create(SelectionRange);
        sr.* = .{ .range = result.items[idx], .parent = current };
        current = sr;
    }
    return .{ .range = result.items[0], .parent = current };
}

fn newRange(document: *TextDocument, start: usize, end: usize) Range {
    return Range.create(document.positionAt(start), document.positionAt(end));
}

fn getOffsetAfterNextToken(sc: *jsonc.JSONScanner, offset: usize, expected: jsonc.SyntaxKind) ?usize {
    sc.setPosition(offset);
    if (sc.scan() == expected) {
        return sc.getTokenOffset() + sc.getTokenLength();
    }
    return null;
}
