// Port of `vscode-markdown-languageservice/src/types/range.ts`.

const position = @import("position.zig");
const Position = position.Position;

pub const Range = struct {
    start: Position,
    end: Position,

    pub fn create(start_line: usize, start_character: usize, end_line: usize, end_character: usize) Range {
        return .{
            .start = .{ .line = start_line, .character = start_character },
            .end = .{ .line = end_line, .character = end_character },
        };
    }

    pub fn fromPositions(start: Position, end: Position) Range {
        return .{ .start = start, .end = end };
    }

    pub fn isEmpty(self: Range) bool {
        return position.eql(self.start, self.end);
    }

    pub fn containsPosition(self: Range, pos: Position) bool {
        return !position.isBefore(pos, self.start) and !position.isBefore(self.end, pos);
    }

    pub fn containsRange(self: Range, other: Range) bool {
        return self.containsPosition(other.start) and self.containsPosition(other.end);
    }
};

/// Upstream `modifyRange`: replace either endpoint while keeping the other.
pub fn modifyRange(range: Range, new_start: ?Position, new_end: ?Position) Range {
    return .{
        .start = new_start orelse range.start,
        .end = new_end orelse range.end,
    };
}

pub fn rangeContains(range: Range, pos: Position) bool {
    return range.containsPosition(pos);
}

const testing = @import("std").testing;

test "range: containment" {
    const outer = Range.create(0, 0, 3, 5);
    try testing.expect(outer.containsPosition(Position.create(1, 2)));
    try testing.expect(outer.containsPosition(Position.create(3, 5)));
    try testing.expect(!outer.containsPosition(Position.create(3, 6)));
    try testing.expect(outer.containsRange(Range.create(1, 0, 2, 0)));
}
