// Port of `src/vs/workbench/contrib/mergeEditor/test/browser/mapping.test.ts`.
//
// The upstream suite builds the `DocumentRangeMap` fixture from `TextLength`
// additions and projects positions parsed from the test titles. Zig has no
// dynamic test titles, so every upstream title becomes its own `test` with the
// same expected string.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TextLength = @import("../../../../../editor/common/core/text/textLength.zig").TextLength;
const mapping = @import("../../browser/model/mapping.zig");
const DocumentRangeMap = mapping.DocumentRangeMap;
const RangeMapping = mapping.RangeMapping;

const MapItem = union(enum) {
    same: []const u8,
    change: [2][]const u8,
};

fn parsePos(str: []const u8) !Position {
    var iterator = std.mem.splitScalar(u8, str, ':');
    const line_count = try std.fmt.parseInt(usize, iterator.next().?, 10);
    const column_count = try std.fmt.parseInt(usize, iterator.next().?, 10);
    return Position.init(line_count, column_count);
}

fn parseLengthObj(str: []const u8) !TextLength {
    var iterator = std.mem.splitScalar(u8, str, ':');
    const line_count = try std.fmt.parseInt(usize, iterator.next().?, 10);
    const column_count = try std.fmt.parseInt(usize, iterator.next().?, 10);
    return .{ .lineCount = line_count, .columnCount = column_count };
}

fn toPosition(length: TextLength) Position {
    return Position.init(length.lineCount + 1, length.columnCount + 1);
}

fn createDocumentRangeMap(allocator: Allocator, items: []const MapItem) !DocumentRangeMap {
    var mappings: std.ArrayList(RangeMapping) = .empty;
    errdefer mappings.deinit(allocator);
    var last_len1 = TextLength{ .lineCount = 0, .columnCount = 0 };
    var last_len2 = TextLength{ .lineCount = 0, .columnCount = 0 };

    for (items) |item| {
        switch (item) {
            .same => |str| {
                const length = try parseLengthObj(str);
                last_len1 = last_len1.add(length);
                last_len2 = last_len2.add(length);
            },
            .change => |pair| {
                const len1 = try parseLengthObj(pair[0]);
                const len2 = try parseLengthObj(pair[1]);
                try mappings.append(allocator, .{
                    .input_range = Range.fromPositions(
                        toPosition(last_len1),
                        toPosition(last_len1.add(len1)),
                    ),
                    .output_range = Range.fromPositions(
                        toPosition(last_len2),
                        toPosition(last_len2.add(len2)),
                    ),
                });
                last_len1 = last_len1.add(len1);
                last_len2 = last_len2.add(len2);
            },
        }
    }

    return DocumentRangeMap.initOwned(try mappings.toOwnedSlice(allocator), @intCast(last_len1.lineCount));
}

fn formatMapping(allocator: Allocator, mapping_value: RangeMapping) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    try mapping_value.toString(&writer.writer);
    return writer.toOwnedSlice();
}

fn projectToString(allocator: Allocator, map: *const DocumentRangeMap, position: []const u8) ![]u8 {
    const projected = map.project(try parsePos(position));
    return formatMapping(allocator, projected);
}

fn expectProjection(allocator: Allocator, map: *const DocumentRangeMap, position: []const u8, expected: []const u8) !void {
    const actual = try projectToString(allocator, map, position);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "merge editor mapping DocumentRangeMap map" {
    const allocator = std.testing.allocator;
    var map = try createDocumentRangeMap(allocator, &.{
        .{ .same = "1:3" },
        .{ .change = .{ "0:2", "0:3" } },
        .{ .same = "1:1" },
        .{ .change = .{ "1:2", "3:3" } },
        .{ .same = "0:2" },
        .{ .change = .{ "0:2", "0:3" } },
    });
    defer map.deinit(allocator);

    const expected = [_][]const u8{
        "[2:4, 2:6) -> [2:4, 2:7)",
        "[3:2, 4:3) -> [3:2, 6:4)",
        "[4:5, 4:7) -> [6:6, 6:9)",
    };

    try std.testing.expectEqual(expected.len, map.range_mappings.len);
    for (map.range_mappings, expected) |range_mapping, expected_string| {
        const actual = try formatMapping(allocator, range_mapping);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(expected_string, actual);
    }
}

fn createTestDocumentRangeMap(allocator: Allocator) !DocumentRangeMap {
    return createDocumentRangeMap(allocator, &.{
        .{ .same = "1:3" },
        .{ .change = .{ "0:2", "0:3" } },
        .{ .same = "1:1" },
        .{ .change = .{ "1:2", "3:3" } },
        .{ .same = "0:2" },
        .{ .change = .{ "0:2", "0:3" } },
    });
}

test "merge editor mapping DocumentRangeMap project 1:1" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "1:1", "[1:1, 1:1) -> [1:1, 1:1)");
}

test "merge editor mapping DocumentRangeMap project 2:3" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "2:3", "[2:3, 2:3) -> [2:3, 2:3)");
}

test "merge editor mapping DocumentRangeMap project 2:4" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "2:4", "[2:4, 2:6) -> [2:4, 2:7)");
}

test "merge editor mapping DocumentRangeMap project 2:5" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "2:5", "[2:4, 2:6) -> [2:4, 2:7)");
}

test "merge editor mapping DocumentRangeMap project 2:6" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "2:6", "[2:6, 2:6) -> [2:7, 2:7)");
}

test "merge editor mapping DocumentRangeMap project 2:7" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "2:7", "[2:7, 2:7) -> [2:8, 2:8)");
}

test "merge editor mapping DocumentRangeMap project 3:1" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "3:1", "[3:1, 3:1) -> [3:1, 3:1)");
}

test "merge editor mapping DocumentRangeMap project 3:2" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "3:2", "[3:2, 4:3) -> [3:2, 6:4)");
}

test "merge editor mapping DocumentRangeMap project 4:2" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "4:2", "[3:2, 4:3) -> [3:2, 6:4)");
}

test "merge editor mapping DocumentRangeMap project 4:3" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "4:3", "[4:3, 4:3) -> [6:4, 6:4)");
}

test "merge editor mapping DocumentRangeMap project 4:4" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "4:4", "[4:4, 4:4) -> [6:5, 6:5)");
}

test "merge editor mapping DocumentRangeMap project 4:5" {
    const allocator = std.testing.allocator;
    var map = try createTestDocumentRangeMap(allocator);
    defer map.deinit(allocator);
    try expectProjection(allocator, &map, "4:5", "[4:5, 4:7) -> [6:6, 6:9)");
}
