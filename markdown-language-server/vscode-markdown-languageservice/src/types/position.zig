// Port of `vscode-markdown-languageservice/src/types/position.ts`.
//
// Native adaptation: positions are zero-based and their character offset is a
// UTF-8 byte count, matching the editor's model columns (AGENTS.md).

const std = @import("std");

pub const Position = struct {
    line: usize = 0,
    character: usize = 0,

    pub fn create(line: usize, character: usize) Position {
        return .{ .line = line, .character = character };
    }

    pub fn translate(self: Position, line_delta: isize, character_delta: isize) Position {
        const next_line = @as(isize, @intCast(self.line)) + line_delta;
        const next_char = @as(isize, @intCast(self.character)) + character_delta;
        return .{
            .line = if (next_line < 0) 0 else @intCast(next_line),
            .character = if (next_char < 0) 0 else @intCast(next_char),
        };
    }
};

pub fn isBefore(pos: Position, other: Position) bool {
    if (pos.line < other.line) return true;
    if (other.line < pos.line) return false;
    return pos.character < other.character;
}

pub fn eql(a: Position, b: Position) bool {
    return a.line == b.line and a.character == b.character;
}

const testing = std.testing;

test "position: translate and ordering" {
    try testing.expect(isBefore(.{ .line = 1, .character = 2 }, .{ .line = 1, .character = 3 }));
    try testing.expect(!isBefore(.{ .line = 2, .character = 0 }, .{ .line = 1, .character = 9 }));
    try testing.expectEqual(Position.create(2, 4), Position.create(1, 2).translate(1, 2));
}
