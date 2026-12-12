// Port of `vscode-json-languageservice/src/services/jsonFolding.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const types = @import("../jsonLanguageTypes.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const FoldingRange = types.FoldingRange;
const FoldingRangeKind = types.FoldingRangeKind;
const FoldingRangesContext = types.FoldingRangesContext;
const Position = types.Position;

const StackKind = enum {
    object,
    array,
    region,
};

const StackEntry = struct {
    start_line: u32,
    kind: StackKind,
};

pub fn getFoldingRanges(allocator: Allocator, document: *TextDocument, context: ?FoldingRangesContext) Allocator.Error![]FoldingRange {
    var ranges: std.ArrayListUnmanaged(FoldingRange) = .empty;
    errdefer ranges.deinit(allocator);
    var nesting_levels: std.ArrayListUnmanaged(usize) = .empty;
    defer nesting_levels.deinit(allocator);
    var stack: std.ArrayListUnmanaged(StackEntry) = .empty;
    defer stack.deinit(allocator);

    var prev_start: ?u32 = null;
    const text = document.getText();
    var sc = jsonc.createScanner(allocator, text, false);
    defer sc.deinit();
    var used_set_position = false;

    var token = sc.scan();
    while (token != .EOF) {
        switch (token) {
            .OpenBraceToken, .OpenBracketToken => {
                const start_line: u32 = if (!used_set_position)
                    @intCast(sc.getTokenStartLine())
                else
                    document.positionAt(sc.getTokenOffset()).line;
                try stack.append(allocator, .{
                    .start_line = start_line,
                    .kind = if (token == .OpenBraceToken) .object else .array,
                });
            },
            .CloseBraceToken, .CloseBracketToken => {
                const kind: StackKind = if (token == .CloseBraceToken) .object else .array;
                if (stack.items.len > 0 and stack.items[stack.items.len - 1].kind == kind) {
                    const entry = stack.pop().?;
                    const line: u32 = if (!used_set_position)
                        @intCast(sc.getTokenStartLine())
                    else
                        document.positionAt(sc.getTokenOffset()).line;
                    if (line > entry.start_line + 1 and (prev_start == null or prev_start.? != entry.start_line)) {
                        try ranges.append(allocator, .{
                            .start_line = entry.start_line,
                            .end_line = line - 1,
                            .kind = if (kind == .object) .object else .array,
                        });
                        try nesting_levels.append(allocator, stack.items.len);
                        prev_start = entry.start_line;
                    }
                }
            },
            .BlockCommentTrivia => {
                const start_line: u32 = if (!used_set_position)
                    @intCast(sc.getTokenStartLine())
                else
                    document.positionAt(sc.getTokenOffset()).line;
                const end_line: u32 = if (!used_set_position)
                    @intCast(sc.line_number)
                else
                    document.positionAt(sc.getTokenOffset() + sc.getTokenLength()).line;
                if (sc.getTokenError() == .UnexpectedEndOfComment and start_line + 1 < document.lineCount()) {
                    sc.setPosition(document.offsetAt(Position.create(start_line + 1, 0)));
                    used_set_position = true;
                } else if (start_line < end_line) {
                    try ranges.append(allocator, .{
                        .start_line = start_line,
                        .end_line = end_line,
                        .kind = .comment,
                    });
                    try nesting_levels.append(allocator, stack.items.len);
                    prev_start = start_line;
                }
            },
            .LineCommentTrivia => {
                const tok_text = text[sc.getTokenOffset() .. sc.getTokenOffset() + sc.getTokenLength()];
                if (matchRegionComment(tok_text)) |is_start| {
                    const line: u32 = if (!used_set_position)
                        @intCast(sc.getTokenStartLine())
                    else
                        document.positionAt(sc.getTokenOffset()).line;
                    if (is_start) {
                        try stack.append(allocator, .{ .start_line = line, .kind = .region });
                    } else {
                        var i = stack.items.len;
                        while (i > 0) {
                            i -= 1;
                            if (stack.items[i].kind == .region) {
                                const entry = stack.items[i];
                                stack.shrinkRetainingCapacity(i);
                                if (line > entry.start_line and (prev_start == null or prev_start.? != entry.start_line)) {
                                    try ranges.append(allocator, .{
                                        .start_line = entry.start_line,
                                        .end_line = line,
                                        .kind = .region,
                                    });
                                    try nesting_levels.append(allocator, stack.items.len);
                                    prev_start = entry.start_line;
                                }
                                break;
                            }
                        }
                    }
                }
            },
            else => {},
        }
        token = sc.scan();
    }

    const range_limit = if (context) |ctx| ctx.range_limit else null;
    if (range_limit == null or ranges.items.len <= range_limit.?) {
        return ranges.toOwnedSlice(allocator);
    }
    const limit = range_limit.?;
    if (context) |ctx| {
        if (ctx.on_range_limit_exceeded) |cb| cb.onExceeded(cb.context, document.uri);
    }

    var counts: [30]usize = @splat(0);
    for (nesting_levels.items) |level| {
        if (level < 30) counts[level] += 1;
    }
    var entries: usize = 0;
    var max_level: usize = 0;
    for (counts, 0..) |n, i| {
        if (n > 0) {
            if (n + entries > limit) {
                max_level = i;
                break;
            }
            entries += n;
        }
    }

    var result: std.ArrayListUnmanaged(FoldingRange) = .empty;
    errdefer result.deinit(allocator);
    for (ranges.items, 0..) |r, i| {
        const level = nesting_levels.items[i];
        if (level < max_level or (level == max_level and entries < limit)) {
            if (level == max_level) entries += 1;
            try result.append(allocator, r);
        }
    }
    ranges.deinit(allocator);
    return result.toOwnedSlice(allocator);
}

/// Matches upstream `/^\/\/\s*#(region\b)|(endregion\b)/`.
/// Returns `true` for `#region`, `false` for `endregion`, `null` otherwise.
fn matchRegionComment(text: []const u8) ?bool {
    if (std.mem.startsWith(u8, text, "//")) {
        var i: usize = 2;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
        if (i < text.len and text[i] == '#') {
            const rest = text[i + 1 ..];
            if (startsWithWord(rest, "region")) return true;
        }
    }
    // Check `endregion\b` anywhere (matches upstream regex alternation!)
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "endregion")) |idx| {
        const after = idx + "endregion".len;
        const word_end = after >= text.len or !isWordChar(text[after]);
        if (word_end) return false;
        pos = idx + 1;
    }
    return null;
}

fn startsWithWord(s: []const u8, word: []const u8) bool {
    if (!std.mem.startsWith(u8, s, word)) return false;
    return s.len == word.len or !isWordChar(s[word.len]);
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}
