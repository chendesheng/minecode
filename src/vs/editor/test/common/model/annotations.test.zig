// Port of selected cases from
// `src/vs/editor/test/common/model/annotations.test.ts`.
//
// Visual notation: `[id:text]` marks/sets an annotation, `<id:text>` deletes
// one in an update. IDs are ASCII strings duplicated for the test lifetime.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const annotations_mod = @import("../../../common/model/tokens/annotations.zig");
const AnnotatedString = annotations_mod.AnnotatedString([]const u8);
const AnnotationsUpdate = annotations_mod.AnnotationsUpdate([]const u8);
const OffsetRange = @import("../../../common/core/ranges/offsetRange.zig").OffsetRange;
const string_edit = @import("../../../common/core/edits/stringEdit.zig");
const StringEdit = string_edit.StringEdit;

const Visual = struct {
    allocator: Allocator,
    annotated: AnnotatedString,
    base: std.ArrayList(u8),
    ids: std.ArrayList([]u8),

    fn init(allocator: Allocator) Visual {
        return .{
            .allocator = allocator,
            .annotated = AnnotatedString.init(allocator),
            .base = .empty,
            .ids = .empty,
        };
    }

    fn deinit(self: *Visual) void {
        self.annotated.deinit();
        self.base.deinit(self.allocator);
        for (self.ids.items) |id| self.allocator.free(id);
        self.ids.deinit(self.allocator);
    }

    fn ownId(self: *Visual, text: []const u8) ![]const u8 {
        const id = try self.allocator.dupe(u8, text);
        try self.ids.append(self.allocator, id);
        return id;
    }
};

fn parseVisual(allocator: Allocator, visual: []const u8) !struct { annotations: ArrayList(AnnotatedString.IAnnotationUpdate), base: std.ArrayList(u8), ids: std.ArrayList([]u8) } {
    var list: ArrayList(AnnotatedString.IAnnotationUpdate) = .empty;
    errdefer list.deinit(allocator);
    var base: std.ArrayList(u8) = .empty;
    errdefer base.deinit(allocator);
    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }

    var i: usize = 0;
    while (i < visual.len) {
        if (visual[i] == '[') {
            const colon = std.mem.indexOfScalarPos(u8, visual, i + 1, ':') orelse return error.InvalidVisual;
            const close = std.mem.indexOfScalarPos(u8, visual, colon + 1, ']') orelse return error.InvalidVisual;
            const id = try allocator.dupe(u8, visual[i + 1 .. colon]);
            try ids.append(allocator, id);
            const start = base.items.len;
            try base.appendSlice(allocator, visual[colon + 1 .. close]);
            try list.append(allocator, .{ .range = OffsetRange.init(start, base.items.len), .annotation = id });
            i = close + 1;
        } else {
            try base.append(allocator, visual[i]);
            i += 1;
        }
    }
    return .{ .annotations = list, .base = base, .ids = ids };
}

fn fromVisual(allocator: Allocator, visual: []const u8) !Visual {
    var parsed = try parseVisual(allocator, visual);
    var result = Visual.init(allocator);
    errdefer result.deinit();
    try result.annotated.setAnnotations(parsed.annotations.items);
    parsed.annotations.deinit(allocator);
    result.ids = parsed.ids;
    result.base = parsed.base;
    parsed.ids = .empty;
    parsed.base = .empty;
    return result;
}

fn toVisual(allocator: Allocator, view: *Visual) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    const annotations = try view.annotated.getAllAnnotations();
    defer allocator.free(annotations);
    var pos: usize = 0;
    for (annotations) |annotation| {
        try result.appendSlice(allocator, view.base.items[pos..annotation.range.start]);
        try result.append(allocator, '[');
        try result.appendSlice(allocator, annotation.annotation);
        try result.append(allocator, ':');
        try result.appendSlice(allocator, view.base.items[annotation.range.start..annotation.range.endExclusive]);
        try result.append(allocator, ']');
        pos = annotation.range.endExclusive;
    }
    try result.appendSlice(allocator, view.base.items[pos..]);
    return result.toOwnedSlice(allocator);
}

fn assertVisual(allocator: Allocator, view: *Visual, expected_visual: []const u8) !void {
    const actual = try toVisual(allocator, view);
    defer allocator.free(actual);
    var expected = try parseVisual(allocator, expected_visual);
    defer {
        expected.annotations.deinit(allocator);
        expected.base.deinit(allocator);
        for (expected.ids.items) |id| allocator.free(id);
        expected.ids.deinit(allocator);
    }
    try std.testing.expectEqualStrings(expected_visual, actual);

    const actual_annotations = try view.annotated.getAllAnnotations();
    defer allocator.free(actual_annotations);
    try std.testing.expectEqual(expected.annotations.items.len, actual_annotations.len);
    for (expected.annotations.items, actual_annotations) |want, got| {
        try std.testing.expectEqualDeep(want.range, got.range);
        try std.testing.expectEqualStrings(want.annotation.?, got.annotation);
    }
}

fn updateFromVisual(allocator: Allocator, visual: []const u8) !struct { update: AnnotationsUpdate, ids: std.ArrayList([]u8) } {
    var updates: ArrayList(AnnotatedString.IAnnotationUpdate) = .empty;
    defer updates.deinit(allocator);
    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);

    var i: usize = 0;
    while (i < visual.len) {
        const is_set = visual[i] == '[';
        const is_delete = visual[i] == '<';
        if (is_set or is_delete) {
            const colon = std.mem.indexOfScalarPos(u8, visual, i + 1, ':') orelse return error.InvalidVisual;
            const close_char: u8 = if (is_set) ']' else '>';
            const close = std.mem.indexOfScalarPos(u8, visual, colon + 1, close_char) orelse return error.InvalidVisual;
            const id = try allocator.dupe(u8, visual[i + 1 .. colon]);
            try ids.append(allocator, id);
            const start = text.items.len;
            try text.appendSlice(allocator, visual[colon + 1 .. close]);
            try updates.append(allocator, .{
                .range = OffsetRange.init(start, text.items.len),
                .annotation = if (is_set) id else null,
            });
            i = close + 1;
        } else {
            try text.append(allocator, visual[i]);
            i += 1;
        }
    }
    return .{ .update = try AnnotationsUpdate.create(allocator, updates.items), .ids = ids };
}

fn applyVisualUpdate(allocator: Allocator, view: *Visual, visual: []const u8) !void {
    var parsed = try updateFromVisual(allocator, visual);
    defer {
        parsed.update.deinit();
        for (parsed.ids.items) |id| allocator.free(id);
        parsed.ids.deinit(allocator);
    }
    try view.annotated.setAnnotations(parsed.update.annotations());
    for (parsed.ids.items) |id| try view.ids.append(view.allocator, id);
    parsed.ids.clearRetainingCapacity();
}

fn applyEditToView(allocator: Allocator, view: *Visual, edit: *const StringEdit) !void {
    const deleted = try view.annotated.applyEdit(edit);
    allocator.free(deleted);
    const new_base = try string_edit.apply(edit, allocator, view.base.items);
    view.base.deinit(allocator);
    view.base = std.ArrayList(u8).fromOwnedSlice(new_base);
}

test "annotations: setAnnotations 1" {
    const allocator = std.testing.allocator;
    var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
    defer view.deinit();
    try applyVisualUpdate(allocator, &view, "[4:Lorem i]");
    try assertVisual(allocator, &view, "[4:Lorem i]psum [2:dolor] sit [3:amet]");
    try applyVisualUpdate(allocator, &view, "Lorem ip[5:s]");
    try assertVisual(allocator, &view, "[4:Lorem i]p[5:s]um [2:dolor] sit [3:amet]");
}

test "annotations: setAnnotations 2" {
    const allocator = std.testing.allocator;
    var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
    defer view.deinit();
    try applyVisualUpdate(allocator, &view, "L<_:orem ipsum d>");
    try applyVisualUpdate(allocator, &view, "[4:Lorem ]");
    try assertVisual(allocator, &view, "[4:Lorem ]ipsum dolor sit [3:amet]");
    try applyVisualUpdate(allocator, &view, "Lorem <_:ipsum dolor sit amet>");
    try applyVisualUpdate(allocator, &view, "[5:Lor]");
    try assertVisual(allocator, &view, "[5:Lor]em ipsum dolor sit amet");
}

test "annotations: setAnnotations 3" {
    const allocator = std.testing.allocator;
    var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
    defer view.deinit();
    try applyVisualUpdate(allocator, &view, "Lore[4:m ipsum dolor ]");
    try assertVisual(allocator, &view, "Lore[4:m ipsum dolor ]sit [3:amet]");
    try applyVisualUpdate(allocator, &view, "Lorem ipsum dolor sit [5:a]");
    try assertVisual(allocator, &view, "Lore[4:m ipsum dolor ]sit [5:a]met");
}

test "annotations: getAnnotationsIntersecting" {
    const allocator = std.testing.allocator;
    var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
    defer view.deinit();
    const first = try view.annotated.getAnnotationsIntersecting(OffsetRange.init(0, 13));
    defer allocator.free(first);
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expectEqualStrings("1", first[0].annotation);
    try std.testing.expectEqualStrings("2", first[1].annotation);

    const second = try view.annotated.getAnnotationsIntersecting(OffsetRange.init(0, 22));
    defer allocator.free(second);
    try std.testing.expectEqual(@as(usize, 3), second.len);
    try std.testing.expectEqualStrings("3", second[2].annotation);
}

test "annotations: applyEdit deletion and insertion" {
    const allocator = std.testing.allocator;
    {
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var edit = try string_edit.replace(allocator, OffsetRange.init(0, 3), "");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:em] ipsum [2:dolor] sit [3:amet]");
    }
    {
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var edit = try string_edit.replace(allocator, OffsetRange.init(1, 3), "XXXXX");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:LXXXXXem] ipsum [2:dolor] sit [3:amet]");
    }
}

test "annotations: applyEdit across/covering annotations" {
    const allocator = std.testing.allocator;
    {
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var edit = try string_edit.replace(allocator, OffsetRange.init(0, 5), "");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, " ipsum [2:dolor] sit [3:amet]");
    }
    {
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var edit = try string_edit.replace(allocator, OffsetRange.init(4, 22), "XXXXX");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:LoreXXXXX][3:amet]");
    }
}

test "annotations: applyEdit insertion positions" {
    const allocator = std.testing.allocator;
    {
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var edit = try string_edit.replace(allocator, OffsetRange.init(17, 17), "XXX");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:Lorem] ipsum [2:dolor]XXX sit [3:amet]");
    }
    {
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var edit = try string_edit.replace(allocator, OffsetRange.init(14, 14), "XXX");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:Lorem] ipsum [2:doXXXlor] sit [3:amet]");
    }
}

test "annotations: rebase" {
    const allocator = std.testing.allocator;
    var a = try fromVisual(allocator, "si[1:tam]et");
    defer a.deinit();
    var b = try fromVisual(allocator, "si[1:tam]et");
    defer b.deinit();

    const id2 = try allocator.dupe(u8, "2");
    defer allocator.free(id2);
    var updates = [_]AnnotatedString.IAnnotationUpdate{
        .{ .range = OffsetRange.init(4, 5), .annotation = id2 },
    };
    var update = try AnnotationsUpdate.create(allocator, &updates);
    defer update.deinit();
    try b.annotated.setAnnotations(update.annotations());

    var edit = try string_edit.replace(allocator, OffsetRange.init(1, 6), "XXX");
    defer edit.deinit();
    try applyEditToView(allocator, &a, &edit);
    try applyEditToView(allocator, &b, &edit);
    try update.rebase(&edit);

    try a.annotated.setAnnotations(update.annotations());
    const a_annotations = try a.annotated.getAllAnnotations();
    defer allocator.free(a_annotations);
    const b_annotations = try b.annotated.getAllAnnotations();
    defer allocator.free(b_annotations);
    try std.testing.expectEqual(a_annotations.len, b_annotations.len);
    for (a_annotations, b_annotations) |left, right| {
        try std.testing.expectEqualDeep(left.range, right.range);
        try std.testing.expectEqualStrings(left.annotation, right.annotation);
    }
}

test "annotations: setAnnotations 4" {
    const allocator = std.testing.allocator;
    var view = try fromVisual(allocator, "Lorem ipsum dolor sit amet, consectetur adipiscing el[:it]");
    defer view.deinit();
    try applyVisualUpdate(allocator, &view, "Lorem ipsum dolor sit amet, consectetur adipiscing el<_:i>t");
    try assertVisual(allocator, &view, "Lorem ipsum dolor sit amet, consectetur adipiscing elit");
}

test "annotations: getAnnotationsIntersecting boundary cases" {
    const allocator = std.testing.allocator;
    {
        var view = try fromVisual(allocator, "[1:Lorem] [2:i]p[3:s]");
        defer view.deinit();
        const r1 = try view.annotated.getAnnotationsIntersecting(OffsetRange.init(5, 7));
        defer allocator.free(r1);
        try std.testing.expectEqual(@as(usize, 1), r1.len);
        try std.testing.expectEqualStrings("2", r1[0].annotation);

        const r2 = try view.annotated.getAnnotationsIntersecting(OffsetRange.init(5, 9));
        defer allocator.free(r2);
        try std.testing.expectEqual(@as(usize, 2), r2.len);
        try std.testing.expectEqualStrings("2", r2[0].annotation);
        try std.testing.expectEqualStrings("3", r2[1].annotation);
    }
    {
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor]");
        defer view.deinit();
        const r1 = try view.annotated.getAnnotationsIntersecting(OffsetRange.init(4, 13));
        defer allocator.free(r1);
        try std.testing.expectEqual(@as(usize, 2), r1.len);
        try std.testing.expectEqualStrings("1", r1[0].annotation);
        try std.testing.expectEqualStrings("2", r1[1].annotation);

        try applyVisualUpdate(allocator, &view, "[3:Lore]m[4: ipsu]");
        try assertVisual(allocator, &view, "[3:Lore]m[4: ipsu]m [2:dolor]");
        const r2 = try view.annotated.getAnnotationsIntersecting(OffsetRange.init(7, 13));
        defer allocator.free(r2);
        try std.testing.expectEqual(@as(usize, 2), r2.len);
        try std.testing.expectEqualStrings("4", r2[0].annotation);
        try std.testing.expectEqualStrings("2", r2[1].annotation);
    }
    {
        var view = try fromVisual(allocator, "[1:Lorem ][2:ip][3:sum]");
        defer view.deinit();
        const r = try view.annotated.getAnnotationsIntersecting(OffsetRange.init(6, 6));
        defer allocator.free(r);
        try std.testing.expectEqual(@as(usize, 1), r.len);
        try std.testing.expectEqualStrings("2", r[0].annotation);
    }
}

test "annotations: applyEdit between, consuming, multi-replacement, and left border" {
    const allocator = std.testing.allocator;
    {
        // applyEdit 4 - deletion between annotations
        var view = try fromVisual(allocator, "[1:Lorem ip]sum and [2:dolor] sit [3:amet]");
        defer view.deinit();
        var edit = try string_edit.delete(allocator, OffsetRange.init(10, 12));
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:Lorem ip]suand [2:dolor] sit [3:amet]");
    }
    {
        // applyEdit 6 - several edits composed
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var e1 = try string_edit.delete(allocator, OffsetRange.init(0, 6));
        defer e1.deinit();
        var e2 = try string_edit.delete(allocator, OffsetRange.init(6, 12));
        defer e2.deinit();
        var e3 = try string_edit.delete(allocator, OffsetRange.init(12, 17));
        defer e3.deinit();
        var e12 = try e1.compose(&e2);
        defer e12.deinit();
        var edit = try e12.compose(&e3);
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "ipsum sit [3:am]");
    }
    {
        // applyEdit 7 - replace then delete composed
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet]");
        defer view.deinit();
        var e1 = try string_edit.replace(allocator, OffsetRange.init(0, 3), "XXXX");
        defer e1.deinit();
        var e2 = try string_edit.delete(allocator, OffsetRange.init(0, 2));
        defer e2.deinit();
        var edit = try e1.compose(&e2);
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:XXem] ipsum [2:dolor] sit [3:amet]");
    }
    {
        // applyEdit 11 - replacement consuming annotation
        var view = try fromVisual(allocator, "[1:L]o[2:rem] [3:i]");
        defer view.deinit();
        var edit = try string_edit.replace(allocator, OffsetRange.init(1, 6), "X");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "[1:L]X[3:i]");
    }
    {
        // applyEdit 12 - multiple disjoint edits
        var view = try fromVisual(allocator, "[1:Lorem] ipsum [2:dolor] sit [3:amet!] [4:done]");
        defer view.deinit();
        var e1 = try string_edit.insert(allocator, 0, "X");
        defer e1.deinit();
        var e2 = try string_edit.delete(allocator, OffsetRange.init(12, 13));
        defer e2.deinit();
        var e3 = try string_edit.replace(allocator, OffsetRange.init(21, 22), "YY");
        defer e3.deinit();
        var e4 = try string_edit.replace(allocator, OffsetRange.init(28, 32), "Z");
        defer e4.deinit();
        var e12 = try e1.compose(&e2);
        defer e12.deinit();
        var e123 = try e12.compose(&e3);
        defer e123.deinit();
        var edit = try e123.compose(&e4);
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "X[1:Lorem] ipsum[2:dolor] sitYY[3:amet!]Z[4:e]");
    }
    {
        // applyEdit 13 - edit on the left border
        var view = try fromVisual(allocator, "lorem ipsum dolor[1: ]");
        defer view.deinit();
        var edit = try string_edit.insert(allocator, 17, "X");
        defer edit.deinit();
        try applyEditToView(allocator, &view, &edit);
        try assertVisual(allocator, &view, "lorem ipsum dolorX[1: ]");
    }
}

test "annotations: applyEdit large-N linear pass" {
    const allocator = std.testing.allocator;
    const IntAnnotated = annotations_mod.AnnotatedString(u32);
    var annotated = IntAnnotated.init(allocator);
    defer annotated.deinit();

    const count: usize = 5000;
    try annotated.annotations.ensureTotalCapacity(allocator, count);
    for (0..count) |i| {
        const start = i * 4;
        annotated.annotations.appendAssumeCapacity(.{
            .range = OffsetRange.init(start, start + 3),
            .annotation = @intCast(i),
        });
    }

    var edit = try string_edit.create(allocator, &.{
        string_edit.StringReplacement.insert(0, "AB"),
        string_edit.StringReplacement.replace(OffsetRange.init(4000, 4003), ""),
        string_edit.StringReplacement.replace(OffsetRange.init(16000, 16001), "XYZ"),
    });
    defer edit.deinit();

    const deleted = try annotated.applyEdit(&edit);
    defer allocator.free(deleted);

    try std.testing.expectEqual(@as(usize, 1), deleted.len);
    try std.testing.expectEqual(@as(u32, 1000), deleted[0].annotation);
    try std.testing.expectEqual(count - 1, annotated.annotations.items.len);
    try std.testing.expectEqual(OffsetRange.init(2, 5), annotated.annotations.items[0].range);
    // Annotation 1001 shifted by +2 - 3 = -1
    try std.testing.expectEqual(OffsetRange.init(4003, 4006), annotated.annotations.items[1000].range);
    // Last annotation shifted by +2 - 3 + 2 = +1
    const last = annotated.annotations.items[annotated.annotations.items.len - 1];
    try std.testing.expectEqual(@as(u32, count - 1), last.annotation);
    try std.testing.expectEqual(OffsetRange.init((count - 1) * 4 + 1, (count - 1) * 4 + 4), last.range);
}
