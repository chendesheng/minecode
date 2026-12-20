// Port of `src/vs/editor/common/model/tokens/annotations.ts`.
//
// Covers set/rebase/applyEdit plus the worker serialization helpers
// (`ISerializedAnnotation`, `serialize`, `deserialize`). Serialized annotation
// values are opaque to this module; the caller supplies the codec.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const arrays = @import("../../../../base/common/arrays.zig");
const OffsetRange = @import("../../core/ranges/offsetRange.zig").OffsetRange;
const StringEdit = @import("../../core/edits/stringEdit.zig").StringEdit;

const SignedRange = struct {
    start: isize,
    endExclusive: isize,

    fn fromOffsetRange(offset_range: OffsetRange) SignedRange {
        return .{
            .start = @intCast(offset_range.start),
            .endExclusive = @intCast(offset_range.endExclusive),
        };
    }

    fn toOffsetRange(self: SignedRange) ?OffsetRange {
        if (self.start < 0 or self.endExclusive < self.start) {
            return null;
        }
        return OffsetRange.init(@intCast(self.start), @intCast(self.endExclusive));
    }

    fn delta(self: SignedRange, offset: isize) SignedRange {
        return .{ .start = self.start + offset, .endExclusive = self.endExclusive + offset };
    }

    fn isEmpty(self: SignedRange) bool {
        return self.start == self.endExclusive;
    }

    fn intersectsOrTouches(self: SignedRange, other: SignedRange) bool {
        return self.start <= other.endExclusive and other.start <= self.endExclusive;
    }

    fn intersectionLength(self: SignedRange, other: SignedRange) isize {
        const start = @max(self.start, other.start);
        const end = @min(self.endExclusive, other.endExclusive);
        return if (end > start) end - start else 0;
    }
};

/// An annotation attached to a range of an annotated string.
pub fn AnnotatedString(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const IAnnotation = struct {
            range: OffsetRange,
            annotation: T,
        };

        pub const IAnnotationUpdate = struct {
            range: OffsetRange,
            annotation: ?T,
        };

        allocator: Allocator,
        /// Annotations are non-intersecting and contiguous in the array.
        annotations: ArrayList(IAnnotation),

        pub fn init(allocator: Allocator) Self {
            return .{
                .allocator = allocator,
                .annotations = .empty,
            };
        }

        pub fn deinit(self: *Self) void {
            self.annotations.deinit(self.allocator);
        }

        pub fn clone(self: *const Self) !Self {
            var result = Self.init(self.allocator);
            errdefer result.deinit();
            try result.annotations.appendSlice(result.allocator, self.annotations.items);
            return result;
        }

        /// Set annotations for a specific range. Annotations should be sorted
        /// and non-overlapping. If the annotation value is undefined, the
        /// annotation is removed.
        pub fn setAnnotations(self: *Self, updates: []const IAnnotationUpdate) !void {
            for (updates) |annotation| {
                const start_index = self.getStartIndexOfIntersectingAnnotation(annotation.range.start);
                const end_index_exclusive = self.getEndIndexOfIntersectingAnnotation(annotation.range.endExclusive);

                if (annotation.annotation) |value| {
                    try self.replaceRange(
                        start_index,
                        end_index_exclusive - start_index,
                        &.{IAnnotation{ .range = annotation.range, .annotation = value }},
                    );
                } else {
                    try self.replaceRange(start_index, end_index_exclusive - start_index, &.{});
                }
            }
        }

        fn replaceRange(self: *Self, start: usize, count: usize, values: []const IAnnotation) !void {
            const safe_start = @min(start, self.annotations.items.len);
            const safe_count = @min(count, self.annotations.items.len - safe_start);
            try self.annotations.replaceRange(self.allocator, safe_start, safe_count, values);
        }

        /// Returns all annotations that intersect with the given offset range.
        pub fn getAnnotationsIntersecting(self: *const Self, offset_range: OffsetRange) ![]IAnnotation {
            const start_index = self.getStartIndexOfIntersectingAnnotation(offset_range.start);
            const end_index_exclusive = self.getEndIndexOfIntersectingAnnotation(offset_range.endExclusive);
            const safe_start = @min(start_index, self.annotations.items.len);
            const safe_end = @min(@max(end_index_exclusive, safe_start), self.annotations.items.len);
            return self.allocator.dupe(IAnnotation, self.annotations.items[safe_start..safe_end]);
        }

        fn getStartIndexOfIntersectingAnnotation(self: *const Self, offset: usize) usize {
            const Context = struct {
                annotations: []const IAnnotation,
                offset: usize,

                fn compare(context: @This(), index: usize) std.math.Order {
                    return std.math.order(context.annotations[index].range.start, context.offset);
                }
            };

            // Find index to the left of the offset.
            const search = arrays.binarySearch2(
                self.annotations.items.len,
                Context{ .annotations = self.annotations.items, .offset = offset },
                Context.compare,
            );

            if (search.found) {
                var start_index = search.index;
                // Also include the next annotation if it ends exactly at offset.
                if (start_index < self.annotations.items.len and
                    self.annotations.items[start_index].range.endExclusive == offset and start_index > 0)
                {
                    start_index -= 1;
                }
                return start_index;
            }

            if (search.index > 0) {
                const candidate = self.annotations.items[search.index - 1].range;
                if (offset >= candidate.start and offset < candidate.endExclusive) return search.index - 1;
            }
            return search.index;
        }

        fn getEndIndexOfIntersectingAnnotation(self: *const Self, offset: usize) usize {
            const Context = struct {
                annotations: []const IAnnotation,
                offset: usize,

                fn compare(context: @This(), index: usize) std.math.Order {
                    return std.math.order(context.annotations[index].range.endExclusive, context.offset);
                }
            };

            // Find index to the right of the offset.
            const search = arrays.binarySearch2(
                self.annotations.items.len,
                Context{ .annotations = self.annotations.items, .offset = offset },
                Context.compare,
            );

            if (search.found) {
                var end_index_exclusive = search.index + 1;
                // Also include the next annotation if it starts exactly at offset.
                if (end_index_exclusive < self.annotations.items.len and
                    self.annotations.items[end_index_exclusive].range.start == offset)
                {
                    end_index_exclusive += 1;
                }
                return end_index_exclusive;
            }

            if (search.index < self.annotations.items.len) {
                const candidate = self.annotations.items[search.index].range;
                if (offset >= candidate.start and offset <= candidate.endExclusive) return search.index + 1;
            }
            return search.index;
        }

        /// Returns a copy of all annotations.
        pub fn getAllAnnotations(self: *const Self) ![]IAnnotation {
            return self.allocator.dupe(IAnnotation, self.annotations.items);
        }

        /// Applies a string edit to the annotated string, updating annotation
        /// ranges accordingly. Returns the annotations that were deleted
        /// (became empty) as a result of the edit.
        pub fn applyEdit(self: *Self, edit: *const StringEdit) ![]IAnnotation {
            const SignedAnnotation = struct {
                range: SignedRange,
                annotation: T,
            };

            var remaining: ArrayList(SignedAnnotation) = .empty;
            defer remaining.deinit(self.allocator);
            try remaining.ensureTotalCapacity(self.allocator, self.annotations.items.len);
            for (self.annotations.items) |annotation| {
                remaining.appendAssumeCapacity(.{
                    .range = SignedRange.fromOffsetRange(annotation.range),
                    .annotation = annotation.annotation,
                });
            }

            var final_annotations: ArrayList(IAnnotation) = .empty;
            errdefer final_annotations.deinit(self.allocator);
            var deleted_annotations: ArrayList(IAnnotation) = .empty;
            errdefer deleted_annotations.deinit(self.allocator);

            var offset: isize = 0;

            for (edit.replacements) |replacement| {
                const replace_range = SignedRange.fromOffsetRange(replacement.replaceRange);

                // Ranges before the current edit.
                while (remaining.items.len > 0 and remaining.items[0].range.endExclusive < replace_range.start) {
                    const annotation = remaining.orderedRemove(0);
                    const moved = annotation.range.delta(offset);
                    if (!moved.isEmpty()) {
                        try final_annotations.append(self.allocator, .{ .range = moved.toOffsetRange() orelse OffsetRange.emptyAt(0), .annotation = annotation.annotation });
                    } else {
                        try deleted_annotations.append(self.allocator, .{ .range = moved.toOffsetRange() orelse OffsetRange.emptyAt(0), .annotation = annotation.annotation });
                    }
                }

                var intersecting: ArrayList(SignedAnnotation) = .empty;
                defer intersecting.deinit(self.allocator);
                while (remaining.items.len > 0 and remaining.items[0].range.intersectsOrTouches(replace_range)) {
                    try intersecting.append(self.allocator, remaining.orderedRemove(0));
                }

                var i = intersecting.items.len;
                while (i > 0) {
                    i -= 1;
                    const annotation = intersecting.items[i];
                    var annotation_range = annotation.range;

                    // Inserted text extends the first intersecting annotation if
                    // the edit truly overlaps it.
                    const should_extend = i == 0 and
                        replace_range.endExclusive > annotation_range.start and
                        replace_range.start < annotation_range.endExclusive;

                    // Annotation shrinks by the overlap then grows with the new
                    // text length.
                    const overlap = annotation_range.intersectionLength(replace_range);
                    annotation_range.endExclusive += -overlap +
                        (if (should_extend) @as(isize, @intCast(replacement.newText.len)) else 0);

                    // If the annotation starts after the edit start, shift left
                    // to the edit start position.
                    const range_ahead_of_replace_range = annotation_range.start - replace_range.start;
                    if (range_ahead_of_replace_range > 0) {
                        annotation_range.start -= range_ahead_of_replace_range;
                        annotation_range.endExclusive -= range_ahead_of_replace_range;
                    }

                    // If the annotation shouldn't be extended AND it is after
                    // or on the edit start, move it after the newly inserted text.
                    if (!should_extend and range_ahead_of_replace_range >= 0) {
                        annotation_range.start += @intCast(replacement.newText.len);
                        annotation_range.endExclusive += @intCast(replacement.newText.len);
                    }

                    // Offset is added again when the annotation is taken from
                    // the queue, so remove it here.
                    const length_delta = replacement.getLengthDelta();
                    annotation_range.start -= length_delta;
                    annotation_range.endExclusive -= length_delta;

                    try remaining.insert(self.allocator, 0, .{ .range = annotation_range, .annotation = annotation.annotation });
                }

                offset += replacement.getLengthDelta();
            }

            while (remaining.items.len > 0) {
                const annotation = remaining.orderedRemove(0);
                const moved = annotation.range.delta(offset);
                if (!moved.isEmpty()) {
                    try final_annotations.append(self.allocator, .{ .range = moved.toOffsetRange() orelse OffsetRange.emptyAt(0), .annotation = annotation.annotation });
                } else {
                    try deleted_annotations.append(self.allocator, .{ .range = moved.toOffsetRange() orelse OffsetRange.emptyAt(0), .annotation = annotation.annotation });
                }
            }

            self.annotations.deinit(self.allocator);
            self.annotations = final_annotations;
            return deleted_annotations.toOwnedSlice(self.allocator);
        }
    };
}

/// A set of annotation updates. Used to rebase annotations through edits.
pub fn AnnotationsUpdate(comptime T: type) type {
    return struct {
        const Self = @This();
        const Annotated = AnnotatedString(T);

        allocator: Allocator,
        updates: ArrayList(Annotated.IAnnotationUpdate),

        pub fn init(allocator: Allocator) Self {
            return .{
                .allocator = allocator,
                .updates = .empty,
            };
        }

        pub fn create(allocator: Allocator, initial_updates: []const Annotated.IAnnotationUpdate) !Self {
            var result = Self.init(allocator);
            errdefer result.deinit();
            try result.updates.appendSlice(result.allocator, initial_updates);
            return result;
        }

        pub fn deinit(self: *Self) void {
            self.updates.deinit(self.allocator);
        }

        pub fn annotations(self: *const Self) []const Annotated.IAnnotationUpdate {
            return self.updates.items;
        }

        pub fn rebase(self: *Self, edit: *const StringEdit) !void {
            var annotated = @import("annotations.zig").AnnotatedString(?T).init(self.allocator);
            defer annotated.deinit();

            for (self.updates.items) |update| {
                try annotated.annotations.append(annotated.allocator, .{ .range = update.range, .annotation = update.annotation });
            }

            const deleted = try annotated.applyEdit(edit);
            self.allocator.free(deleted);

            const all = try annotated.getAllAnnotations();
            defer self.allocator.free(all);

            self.updates.clearRetainingCapacity();
            try self.updates.ensureTotalCapacity(self.allocator, all.len);
            for (all) |annotation| {
                self.updates.appendAssumeCapacity(.{
                    .range = annotation.range,
                    .annotation = annotation.annotation,
                });
            }
        }

        pub fn ISerializedAnnotation(comptime S: type) type {
            return struct {
                range: OffsetRange,
                annotation: ?S,
            };
        }

        /// Serializes the updates. The returned slice is owned by the caller;
        /// any values allocated by `serializing_func` are owned by the caller
        /// as well.
        pub fn serialize(
            self: *const Self,
            allocator: Allocator,
            comptime S: type,
            serializing_func: *const fn (T) S,
        ) ![]ISerializedAnnotation(S) {
            const result = try allocator.alloc(ISerializedAnnotation(S), self.updates.items.len);
            errdefer allocator.free(result);
            for (self.updates.items, 0..) |update, i| {
                result[i] = .{
                    .range = update.range,
                    .annotation = if (update.annotation) |value| serializing_func(value) else null,
                };
            }
            return result;
        }

        pub fn deserialize(
            comptime S: type,
            allocator: Allocator,
            serialized: []const ISerializedAnnotation(S),
            deserializing_func: *const fn (S) T,
        ) !Self {
            var result = Self.init(allocator);
            errdefer result.deinit();
            try result.updates.ensureTotalCapacity(result.allocator, serialized.len);
            for (serialized) |item| {
                result.updates.appendAssumeCapacity(.{
                    .range = item.range,
                    .annotation = if (item.annotation) |value| deserializing_func(value) else null,
                });
            }
            return result;
        }
    };
}

test "AnnotatedString: set and get annotations" {
    const allocator = std.testing.allocator;

    var annotated = AnnotatedString(u32).init(allocator);
    defer annotated.deinit();

    try annotated.setAnnotations(&.{
        .{ .range = OffsetRange.init(0, 2), .annotation = 1 },
        .{ .range = OffsetRange.init(2, 4), .annotation = 2 },
    });

    try std.testing.expectEqual(@as(usize, 2), annotated.annotations.items.len);
    const intersecting = try annotated.getAnnotationsIntersecting(OffsetRange.init(2, 3));
    defer allocator.free(intersecting);
    try std.testing.expectEqual(@as(usize, 1), intersecting.len);

    try annotated.setAnnotations(&.{
        .{ .range = OffsetRange.init(0, 4), .annotation = null },
    });
    try std.testing.expectEqual(@as(usize, 0), annotated.annotations.items.len);
}

test "AnnotatedString: applyEdit" {
    const allocator = std.testing.allocator;
    const string_edit = @import("../../core/edits/stringEdit.zig");

    var annotated = AnnotatedString(u32).init(allocator);
    defer annotated.deinit();

    try annotated.setAnnotations(&.{
        .{ .range = OffsetRange.init(0, 3), .annotation = 1 },
        .{ .range = OffsetRange.init(6, 9), .annotation = 2 },
    });

    var edit = try string_edit.create(allocator, &.{
        string_edit.StringReplacement.replace(OffsetRange.init(1, 2), "XY"),
    });
    defer edit.deinit();

    const deleted = try annotated.applyEdit(&edit);
    defer allocator.free(deleted);

    try std.testing.expectEqual(@as(usize, 2), annotated.annotations.items.len);
    try std.testing.expectEqual(OffsetRange.init(0, 4), annotated.annotations.items[0].range);
    try std.testing.expectEqual(OffsetRange.init(7, 10), annotated.annotations.items[1].range);
}

test "AnnotationsUpdate: rebase" {
    const allocator = std.testing.allocator;
    const string_edit = @import("../../core/edits/stringEdit.zig");

    var update = try AnnotationsUpdate(u32).create(allocator, &.{
        .{ .range = OffsetRange.init(1, 2), .annotation = 5 },
    });
    defer update.deinit();

    var edit = try string_edit.create(allocator, &.{
        string_edit.StringReplacement.insert(0, "AB"),
    });
    defer edit.deinit();

    try update.rebase(&edit);
    try std.testing.expectEqual(@as(usize, 1), update.annotations().len);
    try std.testing.expectEqual(OffsetRange.init(3, 4), update.annotations()[0].range);
}

fn serializeIdentity(value: u32) u32 {
    return value;
}

fn deserializeIdentity(value: u32) u32 {
    return value;
}

test "AnnotationsUpdate: serialize and deserialize round trip" {
    const allocator = std.testing.allocator;

    var update = try AnnotationsUpdate(u32).create(allocator, &.{
        .{ .range = OffsetRange.init(1, 3), .annotation = 7 },
        .{ .range = OffsetRange.init(5, 8), .annotation = null },
        .{ .range = OffsetRange.init(9, 12), .annotation = 9 },
    });
    defer update.deinit();

    const serialized = try update.serialize(allocator, u32, serializeIdentity);
    defer allocator.free(serialized);
    try std.testing.expectEqual(@as(usize, 3), serialized.len);
    try std.testing.expectEqual(@as(?u32, 7), serialized[0].annotation);
    try std.testing.expectEqual(@as(?u32, null), serialized[1].annotation);
    try std.testing.expectEqualDeep(OffsetRange.init(9, 12), serialized[2].range);

    var restored = try AnnotationsUpdate(u32).deserialize(u32, allocator, serialized, deserializeIdentity);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 3), restored.annotations().len);
    try std.testing.expectEqualDeep(update.annotations()[0].range, restored.annotations()[0].range);
    try std.testing.expectEqual(@as(?u32, 7), restored.annotations()[0].annotation);
    try std.testing.expectEqual(@as(?u32, null), restored.annotations()[1].annotation);
    try std.testing.expectEqual(@as(?u32, 9), restored.annotations()[2].annotation);
}
