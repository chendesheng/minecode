// Port of `src/vs/editor/common/model/prefixSumComputer.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const PrefixSumIndexOfResult = struct {
    index: usize,
    remainder: usize,
};

pub const PrefixSumComputer = struct {
    allocator: Allocator,
    values: std.ArrayList(usize),
    prefix_sum: std.ArrayList(usize),
    /// prefix_sum.items[0..valid_prefix_len] contains the computed sums.
    valid_prefix_len: usize = 0,

    pub fn init(allocator: Allocator, values: []const usize) !PrefixSumComputer {
        var owned_values = try std.ArrayList(usize).initCapacity(allocator, values.len);
        errdefer owned_values.deinit(allocator);
        owned_values.appendSliceAssumeCapacity(values);
        var prefix_sum = try std.ArrayList(usize).initCapacity(allocator, values.len);
        errdefer prefix_sum.deinit(allocator);
        prefix_sum.items.len = values.len;
        return .{
            .allocator = allocator,
            .values = owned_values,
            .prefix_sum = prefix_sum,
        };
    }

    pub fn deinit(self: *PrefixSumComputer) void {
        self.values.deinit(self.allocator);
        self.prefix_sum.deinit(self.allocator);
    }

    pub fn getCount(self: *const PrefixSumComputer) usize {
        return self.values.items.len;
    }

    pub fn insertValues(self: *PrefixSumComputer, insert_index: usize, insert_values: []const usize) !bool {
        if (insert_values.len == 0) return false;
        try self.values.insertSlice(self.allocator, insert_index, insert_values);
        self.valid_prefix_len = @min(self.valid_prefix_len, insert_index);
        self.prefix_sum.resize(self.allocator, self.values.items.len) catch unreachable;
        return true;
    }

    pub fn setValue(self: *PrefixSumComputer, index: usize, value: usize) bool {
        if (self.values.items[index] == value) return false;
        self.values.items[index] = value;
        self.valid_prefix_len = @min(self.valid_prefix_len, index);
        return true;
    }

    pub fn removeValues(self: *PrefixSumComputer, start_index: usize, count: usize) bool {
        if (start_index >= self.values.items.len) return false;
        const max_count = self.values.items.len - start_index;
        const actual_count = @min(count, max_count);
        if (actual_count == 0) return false;
        self.values.replaceRange(self.allocator, start_index, actual_count, &.{}) catch unreachable;
        self.prefix_sum.resize(self.allocator, self.values.items.len) catch unreachable;
        self.valid_prefix_len = @min(self.valid_prefix_len, start_index);
        return true;
    }

    pub fn getTotalSum(self: *PrefixSumComputer) usize {
        if (self.values.items.len == 0) return 0;
        return self.getPrefixSum(self.values.items.len - 1);
    }

    pub fn getPrefixSum(self: *PrefixSumComputer, index: usize) usize {
        if (self.values.items.len == 0) return 0;
        const clamped_index = @min(index, self.values.items.len - 1);
        if (clamped_index < self.valid_prefix_len) {
            return self.prefix_sum.items[clamped_index];
        }

        const start = self.valid_prefix_len;
        var sum = if (start == 0) 0 else self.prefix_sum.items[start - 1];
        for (start..clamped_index + 1) |i| {
            sum += self.values.items[i];
            self.prefix_sum.items[i] = sum;
        }
        self.valid_prefix_len = clamped_index + 1;
        return self.prefix_sum.items[clamped_index];
    }

    pub fn getIndexOf(self: *PrefixSumComputer, sum: usize) PrefixSumIndexOfResult {
        const total = self.getTotalSum();
        if (self.values.items.len == 0) return .{ .index = 0, .remainder = sum };
        if (sum >= total) {
            const last = self.values.items.len - 1;
            const sum_before_last = total - self.values.items[last];
            return .{ .index = last, .remainder = sum - sum_before_last };
        }

        var low: usize = 0;
        var high: usize = self.values.items.len - 1;
        var mid: usize = 0;
        var mid_start: usize = 0;
        var mid_stop: usize = 0;
        while (low <= high) {
            mid = low + (high - low) / 2;
            mid_stop = self.prefix_sum.items[mid];
            mid_start = mid_stop - self.values.items[mid];
            if (sum < mid_start) {
                if (mid == 0) break;
                high = mid - 1;
            } else if (sum >= mid_stop) {
                low = mid + 1;
            } else {
                break;
            }
        }
        return .{ .index = mid, .remainder = sum - mid_start };
    }
};

pub const ConstantTimePrefixSumComputer = struct {
    allocator: Allocator,
    values: std.ArrayList(usize),
    is_valid: bool,
    valid_prefix_len: usize = 0,
    prefix_sum: std.ArrayList(usize),
    index_by_sum: std.ArrayList(usize),

    pub fn init(allocator: Allocator, values: []const usize) !ConstantTimePrefixSumComputer {
        var owned_values = try std.ArrayList(usize).initCapacity(allocator, values.len);
        errdefer owned_values.deinit(allocator);
        owned_values.appendSliceAssumeCapacity(values);
        return .{
            .allocator = allocator,
            .values = owned_values,
            .is_valid = false,
            .prefix_sum = .empty,
            .index_by_sum = .empty,
        };
    }

    pub fn deinit(self: *ConstantTimePrefixSumComputer) void {
        self.values.deinit(self.allocator);
        self.prefix_sum.deinit(self.allocator);
        self.index_by_sum.deinit(self.allocator);
    }

    pub fn getTotalSum(self: *ConstantTimePrefixSumComputer) usize {
        self.ensureValid();
        return self.index_by_sum.items.len;
    }

    pub fn getPrefixSum(self: *ConstantTimePrefixSumComputer, count: usize) usize {
        self.ensureValid();
        if (count == 0) return 0;
        return self.prefix_sum.items[count - 1];
    }

    pub fn getIndexOf(self: *ConstantTimePrefixSumComputer, sum: usize) PrefixSumIndexOfResult {
        self.ensureValid();
        if (sum < self.index_by_sum.items.len) {
            const idx = self.index_by_sum.items[sum];
            const above = if (idx > 0) self.prefix_sum.items[idx - 1] else 0;
            return .{ .index = idx, .remainder = sum - above };
        }
        const last = if (self.values.items.len == 0) 0 else self.values.items.len - 1;
        const above = if (last > 0 and last - 1 < self.prefix_sum.items.len) self.prefix_sum.items[last - 1] else 0;
        return .{ .index = last, .remainder = sum - above };
    }

    pub fn setValue(self: *ConstantTimePrefixSumComputer, index: usize, value: usize) void {
        if (self.values.items[index] == value) return;
        self.values.items[index] = value;
        self.invalidate(index);
    }

    pub fn insertValues(self: *ConstantTimePrefixSumComputer, insert_index: usize, insert_values: []const usize) !void {
        try self.values.insertSlice(self.allocator, insert_index, insert_values);
        self.invalidate(insert_index);
    }

    pub fn removeValues(self: *ConstantTimePrefixSumComputer, start: usize, delete_count: usize) void {
        self.values.replaceRange(self.allocator, start, delete_count, &.{}) catch unreachable;
        self.invalidate(start);
    }

    fn invalidate(self: *ConstantTimePrefixSumComputer, index: usize) void {
        self.is_valid = false;
        self.valid_prefix_len = @min(self.valid_prefix_len, index);
    }

    fn ensureValid(self: *ConstantTimePrefixSumComputer) void {
        if (self.is_valid) return;

        const len = self.values.items.len;
        if (self.prefix_sum.capacity < len) {
            self.prefix_sum.ensureTotalCapacityPrecise(self.allocator, len) catch unreachable;
        }
        self.prefix_sum.items.len = len;

        const start = self.valid_prefix_len;
        var running_sum: usize = if (start > 0) self.prefix_sum.items[start - 1] else 0;
        for (start..len) |i| {
            running_sum += self.values.items[i];
            self.prefix_sum.items[i] = running_sum;
        }

        // Resize `index_by_sum` once to the exact total instead of resizing on
        // every element inside the fill loop.
        const total = if (len > 0) self.prefix_sum.items[len - 1] else 0;
        if (self.index_by_sum.capacity < total) {
            self.index_by_sum.ensureTotalCapacityPrecise(self.allocator, total) catch unreachable;
        }
        self.index_by_sum.items.len = total;

        var sum_above: usize = if (start > 0) self.prefix_sum.items[start - 1] else 0;
        for (start..len) |i| {
            const value = self.values.items[i];
            if (value > 0) {
                @memset(self.index_by_sum.items[sum_above .. sum_above + value], i);
                sum_above += value;
            }
        }
        self.is_valid = true;
        self.valid_prefix_len = len;
    }
};

test "prefix sum: total, prefix, and getIndexOf" {
    const allocator = std.testing.allocator;
    var computer = try PrefixSumComputer.init(allocator, &[_]usize{ 2, 3, 0, 4 });
    defer computer.deinit();
    try std.testing.expectEqual(@as(usize, 9), computer.getTotalSum());
    try std.testing.expectEqual(@as(usize, 2), computer.getPrefixSum(0));
    try std.testing.expectEqual(@as(usize, 5), computer.getPrefixSum(1));
    try std.testing.expectEqual(PrefixSumIndexOfResult{ .index = 1, .remainder = 1 }, computer.getIndexOf(3));
    try std.testing.expectEqual(PrefixSumIndexOfResult{ .index = 3, .remainder = 1 }, computer.getIndexOf(6));
}

test "prefix sum: set, insert, and remove" {
    const allocator = std.testing.allocator;
    var computer = try PrefixSumComputer.init(allocator, &[_]usize{ 2, 3, 4 });
    defer computer.deinit();
    try std.testing.expectEqual(2, computer.getPrefixSum(0));
    try std.testing.expect(computer.setValue(2, 6));
    try std.testing.expectEqual(11, computer.getTotalSum());
    try std.testing.expect(computer.setValue(0, 0));
    try std.testing.expectEqual(3, computer.getPrefixSum(1));
    try std.testing.expect(computer.setValue(1, 5));
    try std.testing.expectEqual(@as(usize, 11), computer.getTotalSum());
    try std.testing.expect(try computer.insertValues(1, &[_]usize{ 1, 1 }));
    try std.testing.expectEqual(@as(usize, 13), computer.getTotalSum());
    try std.testing.expect(computer.removeValues(1, 2));
    try std.testing.expectEqual(@as(usize, 11), computer.getTotalSum());
}

test "prefix sum: empty prefixes before insertion and after removal" {
    var computer = try PrefixSumComputer.init(std.testing.allocator, &.{});
    defer computer.deinit();
    try std.testing.expectEqual(0, computer.getPrefixSum(0));
    try std.testing.expect(try computer.insertValues(0, &.{4}));
    try std.testing.expectEqual(4, computer.getPrefixSum(std.math.maxInt(usize)));
    try std.testing.expectEqual(4, computer.getPrefixSum(0));
    try std.testing.expectEqual(PrefixSumIndexOfResult{ .index = 0, .remainder = 5 }, computer.getIndexOf(5));
    try std.testing.expect(computer.removeValues(0, 1));
    try std.testing.expectEqual(0, computer.getPrefixSum(0));
}

test "constant prefix sum: basic operations" {
    const allocator = std.testing.allocator;
    var computer = try ConstantTimePrefixSumComputer.init(allocator, &[_]usize{ 2, 3, 0, 4 });
    defer computer.deinit();
    try std.testing.expectEqual(@as(usize, 9), computer.getTotalSum());
    try std.testing.expectEqual(@as(usize, 5), computer.getPrefixSum(2));
    try std.testing.expectEqual(PrefixSumIndexOfResult{ .index = 1, .remainder = 1 }, computer.getIndexOf(3));
    computer.setValue(0, 1);
    try std.testing.expectEqual(@as(usize, 8), computer.getTotalSum());
}

test "constant prefix sum: total shrinks when trailing values are removed" {
    const allocator = std.testing.allocator;
    var computer = try ConstantTimePrefixSumComputer.init(allocator, &[_]usize{ 1, 2, 3 });
    defer computer.deinit();
    try std.testing.expectEqual(@as(usize, 6), computer.getTotalSum());

    computer.removeValues(2, 1);
    try std.testing.expectEqual(@as(usize, 3), computer.getTotalSum());

    computer.setValue(0, 0);
    try std.testing.expectEqual(@as(usize, 2), computer.getTotalSum());

    computer.removeValues(0, 2);
    try std.testing.expectEqual(0, computer.getTotalSum());
    try computer.insertValues(0, &.{ 0, 3 });
    try std.testing.expectEqual(PrefixSumIndexOfResult{ .index = 1, .remainder = 0 }, computer.getIndexOf(0));
}
