//! Terminal layout coordinates, following WebKit's LayoutUnit representation.
//! A cell is 64 raw units; authoring and dimensionless ratios may use floats,
//! but stored geometry can preserve half-cell and other fractional offsets.
const std = @import("std");

pub const LayoutUnit = packed struct(i32) {
    raw: i32 = 0,

    pub const fractional_bits = 6;
    pub const scale = 1 << fractional_bits;
    pub const zero: LayoutUnit = .{};
    pub const one: LayoutUnit = .{ .raw = scale };
    pub const half: LayoutUnit = .{ .raw = scale / 2 };
    pub const max_val: LayoutUnit = .{ .raw = std.math.maxInt(i32) };
    pub const min_val: LayoutUnit = .{ .raw = std.math.minInt(i32) };

    pub fn fromInt(value: i32) LayoutUnit {
        return fromWide(@as(i64, value) * scale);
    }

    pub fn fromUsize(value: usize) LayoutUnit {
        if (value > @as(usize, std.math.maxInt(i32) / scale)) return max_val;
        return .{ .raw = @as(i32, @intCast(value)) * scale };
    }

    /// Round to the nearest representable unit. NaN is treated as zero;
    /// infinities and finite values outside the range saturate.
    pub fn fromFloat(value: anytype) LayoutUnit {
        const cells: f64 = @floatCast(value);
        if (std.math.isNan(cells)) return zero;
        const scaled = @round(cells * scale);
        if (scaled >= @as(f64, @floatFromInt(max_val.raw))) return max_val;
        if (scaled <= @as(f64, @floatFromInt(min_val.raw))) return min_val;
        return .{ .raw = @intFromFloat(scaled) };
    }

    pub fn toFloat(self: LayoutUnit) f64 {
        return @as(f64, @floatFromInt(self.raw)) / scale;
    }

    fn fromWide(value: i64) LayoutUnit {
        return .{ .raw = @intCast(std.math.clamp(value, min_val.raw, max_val.raw)) };
    }

    pub fn add(a: LayoutUnit, b: LayoutUnit) LayoutUnit {
        return .{ .raw = a.raw +| b.raw };
    }

    pub fn sub(a: LayoutUnit, b: LayoutUnit) LayoutUnit {
        return .{ .raw = a.raw -| b.raw };
    }

    pub fn neg(self: LayoutUnit) LayoutUnit {
        return zero.sub(self);
    }

    pub fn abs(self: LayoutUnit) LayoutUnit {
        return if (self.raw < 0) self.neg() else self;
    }

    pub fn min(a: LayoutUnit, b: LayoutUnit) LayoutUnit {
        return .{ .raw = @min(a.raw, b.raw) };
    }

    pub fn max(a: LayoutUnit, b: LayoutUnit) LayoutUnit {
        return .{ .raw = @max(a.raw, b.raw) };
    }

    pub fn clamp(self: LayoutUnit, lower: LayoutUnit, upper: LayoutUnit) LayoutUnit {
        return .{ .raw = std.math.clamp(self.raw, lower.raw, upper.raw) };
    }

    /// The product and quotient truncate toward zero, like WebKit. Widen
    /// before scaling so intermediate values cannot overflow i32.
    pub fn mul(a: LayoutUnit, b: LayoutUnit) LayoutUnit {
        return fromWide(@divTrunc(@as(i64, a.raw) * b.raw, scale));
    }

    pub fn mulInt(self: LayoutUnit, factor: i64) LayoutUnit {
        const product = std.math.mul(i64, @as(i64, self.raw), factor) catch {
            const positive = (self.raw >= 0) == (factor >= 0);
            return if (positive) max_val else min_val;
        };
        return fromWide(product);
    }

    pub fn mulUsize(self: LayoutUnit, count: usize) LayoutUnit {
        if (self.raw == 0 or count == 0) return zero;
        if (count > std.math.maxInt(i64)) return if (self.raw > 0) max_val else min_val;
        return self.mulInt(@intCast(count));
    }

    pub fn div(a: LayoutUnit, b: LayoutUnit) LayoutUnit {
        if (b.raw == 0) return if (a.raw < 0) min_val else if (a.raw > 0) max_val else zero;
        return fromWide(@divTrunc(@as(i64, a.raw) * scale, b.raw));
    }

    pub fn divInt(self: LayoutUnit, divisor: i32) LayoutUnit {
        if (divisor == 0) return if (self.raw < 0) min_val else if (self.raw > 0) max_val else zero;
        return fromWide(@divTrunc(@as(i64, self.raw), @as(i64, divisor)));
    }

    pub fn mulFloat(self: LayoutUnit, ratio: f64) LayoutUnit {
        return fromFloat(self.toFloat() * ratio);
    }

    pub fn scaleByRatio(self: LayoutUnit, num: f64, den: f64) LayoutUnit {
        const scaled = (@as(f64, @floatFromInt(self.raw)) * num) / den;
        if (std.math.isNan(scaled)) return zero;
        const rounded = @round(scaled);
        if (rounded >= @as(f64, @floatFromInt(max_val.raw))) return max_val;
        if (rounded <= @as(f64, @floatFromInt(min_val.raw))) return min_val;
        return .{ .raw = @intFromFloat(rounded) };
    }

    /// Scale `self` by the non-negative integer ratio `numerator / denominator`,
    /// rounding ties away from zero to match `scaleByRatio` without float ops.
    pub fn scaleByIntRatio(self: LayoutUnit, numerator: usize, denominator: usize) LayoutUnit {
        std.debug.assert(denominator > 0);
        if (self.raw == 0 or numerator == 0) return zero;
        if (numerator <= (1 << 30) and denominator <= std.math.maxInt(i32)) {
            const prod: i64 = @as(i64, self.raw) * @as(i64, @intCast(numerator));
            const den: i64 = @intCast(denominator);
            const half_den: i64 = @divTrunc(den, 2);
            const adjusted: i64 = if (prod >= 0) prod + half_den else prod - half_den;
            return fromWide(@divTrunc(adjusted, den));
        }
        return self.scaleByRatio(@floatFromInt(numerator), @floatFromInt(denominator));
    }

    pub fn floor(self: LayoutUnit) i32 {
        return self.raw >> fractional_bits;
    }

    pub fn ceil(self: LayoutUnit) i32 {
        return @intCast((@as(i64, self.raw) + scale - 1) >> fractional_bits);
    }

    /// Snap edges to the nearest cell, with ties toward positive infinity.
    /// Negative edges are clamped only when converting to grid indices.
    pub fn round(self: LayoutUnit) i32 {
        return @intCast((@as(i64, self.raw) + scale / 2) >> fractional_bits);
    }

    pub fn snap(self: LayoutUnit) usize {
        return @intCast(@max(0, self.round()));
    }
};
