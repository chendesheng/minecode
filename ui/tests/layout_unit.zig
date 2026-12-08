const std = @import("std");
const Unit = @import("ui").LayoutUnit;
const testing = std.testing;

test "LayoutUnit: fixed-point size, conversions and cell snapping" {
    try testing.expectEqual(@as(usize, 4), @sizeOf(Unit));
    try testing.expectEqual(Unit.half, Unit.fromFloat(0.5));
    try testing.expectEqual(@as(f64, -0.5), Unit.fromFloat(-0.5).toFloat());
    try testing.expectEqual(@as(f64, 3.5), Unit.fromFloat(@as(f32, 3.5)).toFloat());
    try testing.expectEqual(@as(i32, -1), Unit.fromFloat(-0.5).floor());
    try testing.expectEqual(@as(i32, 0), Unit.fromFloat(-0.5).ceil());
    try testing.expectEqual(@as(i32, 0), Unit.fromFloat(-0.5).round());
    try testing.expectEqual(@as(usize, 4), Unit.fromFloat(3.5).snap());
    try testing.expectEqual(@as(usize, 0), Unit.fromFloat(-100.0).snap());
    try testing.expectEqual(@as(i32, 33554432), Unit.max_val.ceil());
}

test "LayoutUnit: saturation and widened intermediate arithmetic" {
    try testing.expectEqual(Unit.max_val, Unit.fromUsize(std.math.maxInt(usize)));
    try testing.expectEqual(Unit.min_val, Unit.fromInt(std.math.minInt(i32)));
    try testing.expectEqual(Unit.max_val, Unit.fromFloat(std.math.inf(f64)));
    try testing.expectEqual(Unit.min_val, Unit.fromFloat(-std.math.inf(f64)));
    try testing.expectEqual(Unit.max_val, Unit.max_val.add(Unit.one));
    try testing.expectEqual(Unit.min_val, Unit.min_val.sub(Unit.one));
    try testing.expectEqual(Unit.max_val, Unit.min_val.neg());
    try testing.expectEqual(Unit.max_val, Unit.min_val.abs());
    try testing.expectEqual(Unit.max_val, Unit.max_val.mul(Unit.fromInt(2)));
    try testing.expectEqual(Unit.max_val, Unit.max_val.div(Unit.half));
    try testing.expectEqual(Unit.fromInt(1000000), Unit.fromInt(2000000).mul(Unit.half));
    try testing.expectEqual(Unit.fromInt(1000000), Unit.fromInt(2000000).div(Unit.fromInt(2)));
    try testing.expectEqual(@as(i32, 21), Unit.one.div(Unit.fromInt(3)).raw);
    try testing.expectEqual(Unit.fromFloat(2.5), Unit.fromInt(5).mulFloat(0.5));
    try testing.expectEqual(Unit.fromFloat(2.5), Unit.fromInt(5).scaleByRatio(1, 2));
    try testing.expectEqual(Unit.one, Unit.fromInt(3).scaleByRatio(1, 3));
    try testing.expectEqual(Unit.fromInt(10), Unit.fromInt(2).mulInt(5));
    try testing.expectEqual(Unit.fromInt(10), Unit.fromInt(2).mulUsize(5));
    try testing.expectEqual(Unit.max_val, Unit.max_val.mulUsize(std.math.maxInt(usize)));
    try testing.expectEqual(Unit.min_val, Unit.min_val.mulUsize(std.math.maxInt(usize)));
    try testing.expectEqual(Unit.fromFloat(2.5), Unit.fromInt(5).divInt(2));
    try testing.expectEqual(Unit.fromFloat(-2.5), Unit.fromInt(-5).divInt(2));
    try testing.expectEqual(Unit.max_val, Unit.min_val.divInt(-1));
    try testing.expectEqual(@as(i32, 2133), Unit.fromInt(100).scaleByIntRatio(1, 3).raw);
    try testing.expectEqual(@as(i32, 4267), Unit.fromInt(100).scaleByIntRatio(2, 3).raw);
    try testing.expectEqual(Unit.fromInt(100), Unit.fromInt(100).scaleByIntRatio(3, 3));
    try testing.expectEqual(@as(i32, 1), (Unit{ .raw = 1 }).scaleByIntRatio(1, 2).raw);
    try testing.expectEqual(@as(i32, -1), (Unit{ .raw = -1 }).scaleByIntRatio(1, 2).raw);
    try testing.expectEqual(Unit.one, Unit.half.clamp(Unit.one, Unit.fromInt(2)));
}
