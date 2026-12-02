// Port of `src/vs/workbench/contrib/preferences/common/smartSnippetInserter.ts`.
//
// Terminal adaptation: the upstream API takes an `ITextModel` and a
// `Position` and returns a `Position`; the terminal API takes the document text
// and a 0-based UTF-8 byte offset and returns a 1-based line and byte column.
// The scanner rules, state machine, prepend/append strings and offsets follow
// upstream exactly.
const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../services/language/common/jsonLanguageService/jsonc-parser/src/main.zig");

pub const InsertSnippetResult = struct {
    line: usize,
    column: usize,
    prepend: []const u8,
    append: []const u8,
};

const State = enum { invalid, after_object, before_object };

pub fn insertSnippet(allocator: Allocator, text: []const u8, desired_offset: usize) !InsertSnippetResult {
    const desired_position = @min(desired_offset, text.len);
    var current_state: State = .invalid;
    var last_valid_pos: ?usize = null;
    var last_valid_state: State = .invalid;

    var scanner = jsonc.createScanner(allocator, text, false);
    defer scanner.deinit();
    var array_level: i64 = 0;
    var obj_level: i64 = 0;

    while (true) {
        const token = scanner.scan();
        if (token == .EOF) break;
        const current_pos = scanner.getPosition();

        var good_kind = false;
        switch (token) {
            .OpenBracketToken => {
                good_kind = true;
                array_level += 1;
                updateRangeStatus(&current_state, &last_valid_pos, &last_valid_state, current_pos, .before_object, array_level, obj_level, scanner.getTokenOffset());
            },
            .CloseBracketToken => {
                good_kind = true;
                array_level -= 1;
                updateRangeStatus(&current_state, &last_valid_pos, &last_valid_state, current_pos, .invalid, array_level, obj_level, scanner.getTokenOffset());
            },
            .CommaToken => {
                good_kind = true;
                updateRangeStatus(&current_state, &last_valid_pos, &last_valid_state, current_pos, .before_object, array_level, obj_level, scanner.getTokenOffset());
            },
            .OpenBraceToken => {
                good_kind = true;
                obj_level += 1;
                updateRangeStatus(&current_state, &last_valid_pos, &last_valid_state, current_pos, .invalid, array_level, obj_level, scanner.getTokenOffset());
            },
            .CloseBraceToken => {
                good_kind = true;
                obj_level -= 1;
                updateRangeStatus(&current_state, &last_valid_pos, &last_valid_state, current_pos, .after_object, array_level, obj_level, scanner.getTokenOffset());
            },
            .Trivia, .LineBreakTrivia => good_kind = true,
            else => {},
        }

        if (current_pos >= desired_position and (current_state != .invalid or last_valid_pos != null)) {
            var accept_position: usize = undefined;
            var accept_state: State = undefined;
            if (current_state != .invalid) {
                accept_position = if (good_kind) current_pos else scanner.getTokenOffset();
                accept_state = current_state;
            } else {
                accept_position = last_valid_pos.?;
                accept_state = last_valid_state;
            }
            const position = offsetToPosition(text, accept_position);
            if (accept_state == .after_object) {
                return .{ .line = position.line, .column = position.column, .prepend = ",", .append = "" };
            }
            scanner.setPosition(accept_position);
            return .{
                .line = position.line,
                .column = position.column,
                .prepend = "",
                .append = if (hasOpenBrace(&scanner)) "," else "",
            };
        }
    }

    const position = endPosition(text);
    return .{ .line = position.line, .column = position.column, .prepend = "\n[", .append = "]" };
}

fn updateRangeStatus(
    current_state: *State,
    last_valid_pos: *?usize,
    last_valid_state: *State,
    pos: usize,
    state: State,
    array_level: i64,
    obj_level: i64,
    token_offset: usize,
) void {
    if (state != .invalid and array_level == 1 and obj_level == 0) {
        current_state.* = state;
        last_valid_pos.* = pos;
        last_valid_state.* = state;
    } else if (current_state.* != .invalid) {
        current_state.* = .invalid;
        last_valid_pos.* = token_offset;
    }
}

fn hasOpenBrace(scanner: *jsonc.JSONScanner) bool {
    while (scanner.scan() != .EOF) {
        if (scanner.getToken() == .OpenBraceToken) return true;
    }
    return false;
}

fn offsetToPosition(text: []const u8, offset: usize) struct { line: usize, column: usize } {
    const clamped = @min(offset, text.len);
    var line: usize = 1;
    var line_start: usize = 0;
    var index: usize = 0;
    while (index < clamped) : (index += 1) {
        if (text[index] == '\n') {
            line += 1;
            line_start = index + 1;
        }
    }
    return .{ .line = line, .column = clamped - line_start + 1 };
}

fn endPosition(text: []const u8) struct { line: usize, column: usize } {
    var line: usize = 1;
    var line_start: usize = 0;
    for (text, 0..) |character, index| {
        if (character == '\n') {
            line += 1;
            line_start = index + 1;
        }
    }
    return .{ .line = line, .column = text.len - line_start + 1 };
}

test "SmartSnippetInserter: empty and comment-only text appends a new array" {
    const allocator = std.testing.allocator;
    const empty = try insertSnippet(allocator, "", 0);
    try std.testing.expectEqual(@as(usize, 1), empty.line);
    try std.testing.expectEqual(@as(usize, 1), empty.column);
    try std.testing.expectEqualStrings("\n[", empty.prepend);
    try std.testing.expectEqualStrings("]", empty.append);

    const comment = try insertSnippet(allocator, "// just some text", 0);
    try std.testing.expectEqual(@as(usize, 1), comment.line);
    try std.testing.expectEqual(@as(usize, 18), comment.column);
}

test "SmartSnippetInserter: empty array stays empty" {
    const allocator = std.testing.allocator;
    const result = try insertSnippet(allocator, "// just some text\n[]", 0);
    try std.testing.expectEqual(@as(usize, 2), result.line);
    try std.testing.expectEqual(@as(usize, 2), result.column);
    try std.testing.expectEqualStrings("", result.prepend);
    try std.testing.expectEqualStrings("", result.append);
}

test "SmartSnippetInserter: after an object prepends a comma" {
    const allocator = std.testing.allocator;
    const text = "[\n    {}\n]";
    const result = try insertSnippet(allocator, text, text.len);
    try std.testing.expectEqual(@as(usize, 3), result.line);
    try std.testing.expectEqualStrings(",", result.prepend);
    try std.testing.expectEqualStrings("", result.append);
}

test "SmartSnippetInserter: before an object appends a comma when one is open" {
    const allocator = std.testing.allocator;
    const text = "[\n    { }\n]";
    const result = try insertSnippet(allocator, text, 2);
    try std.testing.expectEqual(@as(usize, 2), result.line);
    try std.testing.expectEqualStrings("", result.prepend);
    try std.testing.expectEqualStrings(",", result.append);
}
