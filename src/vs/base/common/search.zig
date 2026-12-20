// Port of `src/vs/base/common/search.ts`.
//
// Case preservation needs Unicode case mapping upstream (`toUpperCase` /
// `toLowerCase`). The Zig port maps ASCII letters and leaves other codepoints
// unchanged, which matches the upstream tests and the replace strings the
// editor produces; non-ASCII case folding is a documented limitation.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn buildReplaceStringWithCasePreserved(
    allocator: Allocator,
    matches: ?[]const []const u8,
    pattern: []const u8,
) ![]u8 {
    const match: []const u8 = if (matches) |values|
        (if (values.len > 0) values[0] else "")
    else
        "";

    if (match.len == 0) {
        return allocator.dupe(u8, pattern);
    }

    const contains_hyphens = validateSpecificSpecialCharacter(match, pattern, '-');
    const contains_underscores = validateSpecificSpecialCharacter(match, pattern, '_');
    if (contains_hyphens and !contains_underscores) {
        return buildReplaceStringForSpecificSpecialCharacter(allocator, match, pattern, '-');
    } else if (!contains_hyphens and contains_underscores) {
        return buildReplaceStringForSpecificSpecialCharacter(allocator, match, pattern, '_');
    }

    if (isAllUpperCase(match)) {
        return mapAll(allocator, pattern, .upper);
    }
    if (isAllLowerCase(match)) {
        return mapAll(allocator, pattern, .lower);
    }
    if (containsUppercaseCharacter(match[0])) {
        return mapFirst(allocator, pattern, .upper);
    }
    if (!containsUppercaseCharacter(match[0])) {
        return mapFirst(allocator, pattern, .lower);
    }
    return allocator.dupe(u8, pattern);
}

const Case = enum { upper, lower };

fn validateSpecificSpecialCharacter(match: []const u8, pattern: []const u8, special: u8) bool {
    const in_match = std.mem.indexOfScalar(u8, match, special) != null;
    const in_pattern = std.mem.indexOfScalar(u8, pattern, special) != null;
    return in_match and in_pattern and countSegments(match, special) == countSegments(pattern, special);
}

fn buildReplaceStringForSpecificSpecialCharacter(
    allocator: Allocator,
    match: []const u8,
    pattern: []const u8,
    special: u8,
) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    const segment_count = countSegments(pattern, special);
    var index: usize = 0;
    while (index < segment_count) : (index += 1) {
        const pattern_segment = segmentAt(pattern, special, index);
        const match_segment = segmentAt(match, special, index);
        const replaced = try buildPreservedSegment(allocator, match_segment, pattern_segment);
        defer allocator.free(replaced);
        try result.appendSlice(allocator, replaced);
        try result.append(allocator, special);
    }

    if (result.items.len == 0) return result.toOwnedSlice(allocator);
    _ = result.pop();
    return result.toOwnedSlice(allocator);
}

/// Splits one segment and recurses, mirroring upstream's
/// `buildReplaceStringWithCasePreserved([segment], patternSegment)`.
fn buildPreservedSegment(allocator: Allocator, match: []const u8, pattern: []const u8) ![]u8 {
    if (match.len == 0) return allocator.dupe(u8, pattern);
    if (isAllUpperCase(match)) return mapAll(allocator, pattern, .upper);
    if (isAllLowerCase(match)) return mapAll(allocator, pattern, .lower);
    if (containsUppercaseCharacter(match[0])) return mapFirst(allocator, pattern, .upper);
    if (!containsUppercaseCharacter(match[0])) return mapFirst(allocator, pattern, .lower);
    return allocator.dupe(u8, pattern);
}

fn countSegments(text: []const u8, separator: u8) usize {
    var count: usize = 1;
    for (text) |byte| {
        if (byte == separator) count += 1;
    }
    return count;
}

fn segmentAt(text: []const u8, separator: u8, index: usize) []const u8 {
    var current: usize = 0;
    var start: usize = 0;
    for (text, 0..) |byte, offset| {
        if (byte != separator) continue;
        if (current == index) return text[start..offset];
        current += 1;
        start = offset + 1;
    }
    return text[start..];
}

fn isAllUpperCase(text: []const u8) bool {
    var offset: usize = 0;
    while (offset < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
        const end = @min(offset + length, text.len);
        if (end == offset + 1 and std.ascii.isLower(text[offset])) return false;
        offset = end;
    }
    return true;
}

fn isAllLowerCase(text: []const u8) bool {
    for (text) |byte| {
        if (std.ascii.isUpper(byte)) return false;
    }
    return true;
}

fn containsUppercaseCharacter(byte: u8) bool {
    return std.ascii.isUpper(byte);
}

fn mapAll(allocator: Allocator, text: []const u8, case: Case) ![]u8 {
    const result = try allocator.dupe(u8, text);
    for (result) |*byte| {
        byte.* = switch (case) {
            .upper => std.ascii.toUpper(byte.*),
            .lower => std.ascii.toLower(byte.*),
        };
    }
    return result;
}

fn mapFirst(allocator: Allocator, text: []const u8, case: Case) ![]u8 {
    const result = try allocator.dupe(u8, text);
    if (result.len == 0) return result;
    result[0] = switch (case) {
        .upper => std.ascii.toUpper(result[0]),
        .lower => std.ascii.toLower(result[0]),
    };
    return result;
}

test "search: case preserved replace strings" {
    const allocator = std.testing.allocator;

    const Expected = struct { match: []const []const u8, pattern: []const u8, expected: []const u8 };
    const cases = [_]Expected{
        .{ .match = &.{"abc"}, .pattern = "Def", .expected = "def" },
        .{ .match = &.{"Abc"}, .pattern = "Def", .expected = "Def" },
        .{ .match = &.{"ABC"}, .pattern = "Def", .expected = "DEF" },
        .{ .match = &.{ "abc", "Abc" }, .pattern = "Def", .expected = "def" },
        .{ .match = &.{ "Abc", "abc" }, .pattern = "Def", .expected = "Def" },
        .{ .match = &.{ "ABC", "abc" }, .pattern = "Def", .expected = "DEF" },
        .{ .match = &.{ "aBc", "abc" }, .pattern = "Def", .expected = "def" },
        .{ .match = &.{"AbC"}, .pattern = "Def", .expected = "Def" },
        .{ .match = &.{"aBC"}, .pattern = "Def", .expected = "def" },
        .{ .match = &.{"aBc"}, .pattern = "DeF", .expected = "deF" },
        .{ .match = &.{"Foo-Bar"}, .pattern = "newfoo-newbar", .expected = "Newfoo-Newbar" },
        .{ .match = &.{"Foo-Bar-Abc"}, .pattern = "newfoo-newbar-newabc", .expected = "Newfoo-Newbar-Newabc" },
        .{ .match = &.{"Foo-Bar-abc"}, .pattern = "newfoo-newbar", .expected = "Newfoo-newbar" },
        .{ .match = &.{"foo-Bar"}, .pattern = "newfoo-newbar", .expected = "newfoo-Newbar" },
        .{ .match = &.{"foo-BAR"}, .pattern = "newfoo-newbar", .expected = "newfoo-NEWBAR" },
        .{ .match = &.{"foO-BAR"}, .pattern = "NewFoo-NewBar", .expected = "newFoo-NEWBAR" },
        .{ .match = &.{"Foo_Bar"}, .pattern = "newfoo_newbar", .expected = "Newfoo_Newbar" },
        .{ .match = &.{"Foo_Bar_Abc"}, .pattern = "newfoo_newbar_newabc", .expected = "Newfoo_Newbar_Newabc" },
        .{ .match = &.{"Foo_Bar_abc"}, .pattern = "newfoo_newbar", .expected = "Newfoo_newbar" },
        .{ .match = &.{"Foo_Bar-abc"}, .pattern = "newfoo_newbar-abc", .expected = "Newfoo_newbar-abc" },
        .{ .match = &.{"foo_Bar"}, .pattern = "newfoo_newbar", .expected = "newfoo_Newbar" },
        .{ .match = &.{"Foo_BAR"}, .pattern = "newfoo_newbar", .expected = "Newfoo_NEWBAR" },
    };

    for (cases) |item| {
        const actual = try buildReplaceStringWithCasePreserved(allocator, item.match, item.pattern);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(item.expected, actual);
    }
}

// Shared replacement parser from editor/contrib/find/browser/replacePattern.ts.
// Both editor Find and workspace Search use the same capture and case rules.
pub const Kind = enum {
    static_value,
    dynamic_pieces,
};

/// A static string, or an index into the match array. Upstream's
/// `ReplacePiece` uses `staticValue === null` to distinguish the two.
pub const Piece = struct {
    static_value: ?[]const u8 = null,
    match_index: usize = 0,
    case_ops: []const u8 = &.{},

    pub fn staticValue(value: []const u8) Piece {
        return .{ .static_value = value };
    }

    pub fn matchIndex(index: usize) Piece {
        return .{ .match_index = index };
    }

    pub fn caseOps(index: usize, ops: []const u8) Piece {
        return .{ .match_index = index, .case_ops = ops };
    }
};

pub const ReplacePattern = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    kind: Kind = .static_value,
    static_value: []const u8 = "",
    pieces: []const Piece = &.{},

    pub fn init(allocator: Allocator, pieces: []const Piece) !ReplacePattern {
        var self = ReplacePattern{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer self.arena.deinit();

        const arena = self.arena.allocator();
        if (pieces.len == 0) {
            self.kind = .static_value;
            self.static_value = "";
            return self;
        }
        if (pieces.len == 1 and pieces[0].static_value != null) {
            self.kind = .static_value;
            self.static_value = try arena.dupe(u8, pieces[0].static_value.?);
            return self;
        }

        self.kind = .dynamic_pieces;
        const copied = try arena.alloc(Piece, pieces.len);
        for (pieces, 0..) |piece, index| {
            copied[index] = piece;
            if (piece.static_value) |value| {
                copied[index].static_value = try arena.dupe(u8, value);
            }
            copied[index].case_ops = try arena.dupe(u8, piece.case_ops);
        }
        self.pieces = copied;
        return self;
    }

    pub fn fromStaticValue(allocator: Allocator, value: []const u8) !ReplacePattern {
        return init(allocator, &.{Piece.staticValue(value)});
    }

    pub fn deinit(self: *ReplacePattern) void {
        self.arena.deinit();
    }

    pub fn hasReplacementPatterns(self: *const ReplacePattern) bool {
        return self.kind == .dynamic_pieces;
    }

    pub fn buildReplaceString(
        self: *const ReplacePattern,
        allocator: Allocator,
        matches: ?[]const []const u8,
        preserve_case: bool,
    ) ![]u8 {
        if (self.kind == .static_value) {
            if (preserve_case) {
                return buildReplaceStringWithCasePreserved(allocator, matches, self.static_value);
            }
            return allocator.dupe(u8, self.static_value);
        }

        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);

        for (self.pieces) |piece| {
            if (piece.static_value) |value| {
                try result.appendSlice(allocator, value);
                continue;
            }

            const start = result.items.len;
            try appendSubstitute(&result, allocator, piece.match_index, matches);
            if (piece.case_ops.len > 0) {
                applyCaseOps(result.items[start..], piece.case_ops);
            }
        }

        return result.toOwnedSlice(allocator);
    }
};

fn appendSubstitute(
    result: *std.ArrayList(u8),
    allocator: Allocator,
    match_index: usize,
    matches: ?[]const []const u8,
) !void {
    const values = matches orelse return;
    if (match_index == 0) {
        if (values.len > 0) try result.appendSlice(allocator, values[0]);
        return;
    }

    var remainder: [32]u8 = undefined;
    var remainder_len: usize = 0;
    var index = match_index;
    while (index > 0) {
        if (index < values.len) {
            try result.appendSlice(allocator, values[index]);
            var digit = remainder_len;
            while (digit > 0) {
                digit -= 1;
                try result.append(allocator, remainder[digit]);
            }
            return;
        }
        if (remainder_len == remainder.len) break;
        remainder[remainder_len] = '0' + @as(u8, @intCast(index % 10));
        remainder_len += 1;
        index /= 10;
    }

    try result.append(allocator, '$');
    var digit = remainder_len;
    while (digit > 0) {
        digit -= 1;
        try result.append(allocator, remainder[digit]);
    }
}

/// Applies `\U`, `\u`, `\L`, `\l` to the substituted text. Case mapping is
/// ASCII-only (see `search.zig`), but a non-ASCII codepoint still consumes one
/// `u`/`l` operation, as a UTF-16 code unit does upstream.
fn applyCaseOps(buffer: []u8, ops: []const u8) void {
    var op_index: usize = 0;
    var offset: usize = 0;
    while (offset < buffer.len) {
        if (op_index >= ops.len) return;
        const length = std.unicode.utf8ByteSequenceLength(buffer[offset]) catch 1;
        const end = @min(offset + length, buffer.len);
        switch (ops[op_index]) {
            'U' => buffer[offset] = std.ascii.toUpper(buffer[offset]),
            'u' => {
                buffer[offset] = std.ascii.toUpper(buffer[offset]);
                op_index += 1;
            },
            'L' => buffer[offset] = std.ascii.toLower(buffer[offset]),
            'l' => {
                buffer[offset] = std.ascii.toLower(buffer[offset]);
                op_index += 1;
            },
            else => {},
        }
        offset = end;
    }
}

const Builder = struct {
    outer: Allocator,
    arena: Allocator,
    source: []const u8,
    last: usize = 0,
    pieces: std.ArrayList(Piece),
    current_static: std.ArrayList(u8),

    fn init(outer: Allocator, arena: Allocator, source: []const u8) Builder {
        return .{
            .outer = outer,
            .arena = arena,
            .source = source,
            .pieces = .empty,
            .current_static = .empty,
        };
    }

    fn deinit(self: *Builder) void {
        self.pieces.deinit(self.outer);
        self.current_static.deinit(self.outer);
    }

    fn emitUnchanged(self: *Builder, to: usize) !void {
        try self.current_static.appendSlice(self.outer, self.source[self.last..to]);
        self.last = to;
    }

    fn emitStatic(self: *Builder, value: []const u8, to: usize) !void {
        try self.current_static.appendSlice(self.outer, value);
        self.last = to;
    }

    fn emitMatchIndex(self: *Builder, index: usize, to: usize, case_ops: []const u8) !void {
        if (self.current_static.items.len != 0) {
            try self.pieces.append(self.outer, .{ .static_value = try self.arena.dupe(u8, self.current_static.items) });
            self.current_static.clearRetainingCapacity();
        }
        try self.pieces.append(self.outer, .{
            .match_index = index,
            .case_ops = try self.arena.dupe(u8, case_ops),
        });
        self.last = to;
    }

    fn finalize(self: *Builder) !ReplacePattern {
        try self.emitUnchanged(self.source.len);
        if (self.current_static.items.len != 0) {
            try self.pieces.append(self.outer, .{ .static_value = try self.arena.dupe(u8, self.current_static.items) });
            self.current_static.clearRetainingCapacity();
        }
        return ReplacePattern.init(self.outer, self.pieces.items);
    }
};

pub fn parseReplaceString(allocator: Allocator, replace_string: []const u8) !ReplacePattern {
    if (replace_string.len == 0) {
        return ReplacePattern.init(allocator, &.{});
    }

    var temp = std.heap.ArenaAllocator.init(allocator);
    defer temp.deinit();

    var builder = Builder.init(allocator, temp.allocator(), replace_string);
    defer builder.deinit();

    var case_ops: std.ArrayList(u8) = .empty;
    defer case_ops.deinit(allocator);

    const length = replace_string.len;
    var index: usize = 0;
    while (index < length) : (index += 1) {
        const byte = replace_string[index];

        if (byte == '\\') {
            index += 1;
            if (index >= length) break;

            switch (replace_string[index]) {
                '\\' => {
                    try builder.emitUnchanged(index - 1);
                    try builder.emitStatic("\\", index + 1);
                },
                'n' => {
                    try builder.emitUnchanged(index - 1);
                    try builder.emitStatic("\n", index + 1);
                },
                't' => {
                    try builder.emitUnchanged(index - 1);
                    try builder.emitStatic("\t", index + 1);
                },
                'u', 'U', 'l', 'L' => {
                    try builder.emitUnchanged(index - 1);
                    try builder.emitStatic("", index + 1);
                    try case_ops.append(allocator, replace_string[index]);
                },
                else => {},
            }
            continue;
        }

        if (byte != '$') continue;

        index += 1;
        if (index >= length) break;

        const next = replace_string[index];
        if (next == '$') {
            try builder.emitUnchanged(index - 1);
            try builder.emitStatic("$", index + 1);
            continue;
        }

        if (next == '0' or next == '&') {
            try builder.emitUnchanged(index - 1);
            try builder.emitMatchIndex(0, index + 1, case_ops.items);
            case_ops.clearRetainingCapacity();
            continue;
        }

        if (next >= '1' and next <= '9') {
            var match_index: usize = next - '0';
            if (index + 1 < length) {
                const next_next = replace_string[index + 1];
                if (next_next >= '0' and next_next <= '9') {
                    index += 1;
                    match_index = match_index * 10 + (next_next - '0');
                    try builder.emitUnchanged(index - 2);
                    try builder.emitMatchIndex(match_index, index + 1, case_ops.items);
                    case_ops.clearRetainingCapacity();
                    continue;
                }
            }
            try builder.emitUnchanged(index - 1);
            try builder.emitMatchIndex(match_index, index + 1, case_ops.items);
            case_ops.clearRetainingCapacity();
        }
    }

    return builder.finalize();
}
