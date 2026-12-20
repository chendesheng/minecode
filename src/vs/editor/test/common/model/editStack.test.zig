// Port of `src/vs/editor/test/common/model/editStack.test.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Selection = @import("../../../common/core/selection.zig").Selection;
const EOL = @import("../../../common/core/misc/eolCounter.zig").EOL;
const TextChange = @import("../../../common/core/textChange.zig").TextChange;
const String = @import("../../../../base/common/strings.zig").String;
const editStack = @import("../../../common/model/editStack.zig");
const SingleModelEditStackDataUnserialized = editStack.SingleModelEditStackDataUnserialized;

fn dupeSelections(allocator: Allocator, selections: []const Selection) ![]Selection {
    return try allocator.dupe(Selection, selections);
}

test "EditStack: issue #118041: unicode character undo bug" {
    const allocator = std.testing.allocator;

    var changes: ArrayList(TextChange) = .empty;
    try changes.append(allocator, TextChange.init(
        428,
        String.initBorrowed("\u{feff}"),
        428,
        String.initBorrowed(""),
    ));

    var data = SingleModelEditStackDataUnserialized{
        .allocator = allocator,
        .beforeVersionId = 1,
        .afterVersionId = 2,
        .beforeEOL = .LF,
        .afterEOL = .LF,
        .beforeCursorState = try dupeSelections(allocator, &[_]Selection{Selection.init(10, 2, 10, 2)}),
        .afterCursorState = try dupeSelections(allocator, &[_]Selection{Selection.init(10, 1, 10, 1)}),
        .changes = changes,
    };
    defer data.deinit();

    var buff = try data.serialize();
    defer buff.deinit(allocator);

    var actual = try SingleModelEditStackDataUnserialized.deserialize(allocator, buff.items);
    defer actual.deinit();

    try std.testing.expectEqual(@as(u32, 1), actual.beforeVersionId);
    try std.testing.expectEqual(@as(u32, 2), actual.afterVersionId);
    try std.testing.expectEqual(EOL.LF, actual.beforeEOL);
    try std.testing.expectEqual(EOL.LF, actual.afterEOL);
    try std.testing.expectEqual(@as(usize, 1), actual.changes.items.len);
    try std.testing.expectEqualStrings("\u{feff}", actual.changes.items[0].oldText.items);
    try std.testing.expectEqualStrings("", actual.changes.items[0].newText.items);

    const before = actual.beforeCursorState.?;
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqual(@as(usize, 10), before[0].startLineNumber);
    try std.testing.expectEqual(@as(usize, 2), before[0].startColumn);
    try std.testing.expectEqual(@as(usize, 10), before[0].endLineNumber);
    try std.testing.expectEqual(@as(usize, 2), before[0].endColumn);
    try std.testing.expectEqual(@as(usize, 10), before[0].selectionStartLineNumber);
    try std.testing.expectEqual(@as(usize, 2), before[0].selectionStartColumn);
    try std.testing.expectEqual(@as(usize, 10), before[0].positionLineNumber);
    try std.testing.expectEqual(@as(usize, 2), before[0].positionColumn);

    const after = actual.afterCursorState.?;
    try std.testing.expectEqual(@as(usize, 1), after.len);
    try std.testing.expectEqual(@as(usize, 10), after[0].startLineNumber);
    try std.testing.expectEqual(@as(usize, 1), after[0].startColumn);
    try std.testing.expectEqual(@as(usize, 10), after[0].endLineNumber);
    try std.testing.expectEqual(@as(usize, 1), after[0].endColumn);
}

test "EditStack: split returns independent elements" {
    const allocator = std.testing.allocator;
    const uri = try std.Uri.parse("file:///split-test");

    var changes: ArrayList(TextChange) = .empty;
    try changes.append(allocator, TextChange.init(
        0,
        String.initBorrowed("a"),
        1,
        String.initBorrowed("b"),
    ));
    const data = SingleModelEditStackDataUnserialized{
        .allocator = allocator,
        .beforeVersionId = 1,
        .afterVersionId = 2,
        .beforeEOL = .LF,
        .afterEOL = .LF,
        .beforeCursorState = null,
        .afterCursorState = null,
        .changes = changes,
    };
    const single = try allocator.create(editStack.SingleModelEditStackElement);
    single.* = .{
        .allocator = allocator,
        .model = .{ .uri = uri },
        ._data = .{ .unserialized = data },
        .label = "test",
        .code = "test",
        .confirmBeforeUndo = null,
    };
    var element = editStack.EditStackElement{ .single_model = single };
    defer element.deinit();

    // The scope and explicit implementation tag identify the concrete editor
    // element, even if a generic element shares its callback addresses.
    var resource_handle = element.platform();
    try std.testing.expect(editStack.EditStackElement.fromPlatform(&resource_handle).?.single_model == single);
    resource_handle.resource.kind = .generic;
    try std.testing.expect(editStack.EditStackElement.fromPlatform(&resource_handle) == null);

    var multi = try editStack.MultiModelEditStackElement.init(allocator, "test", "test", &.{});
    defer multi.deinit();
    var workspace_handle = (editStack.EditStackElement{ .multi_model = &multi }).platform();
    try std.testing.expect(editStack.EditStackElement.fromPlatform(&workspace_handle).?.multi_model == &multi);
    workspace_handle.workspace.kind = .generic;
    try std.testing.expect(editStack.EditStackElement.fromPlatform(&workspace_handle) == null);

    const split = try element.split(allocator);
    defer {
        for (split) |item| item.deinit();
        allocator.free(split);
    }
    try std.testing.expectEqual(@as(usize, 1), split.len);

    var serialized = try element.toString();
    defer serialized.deinit(allocator);
    var split_serialized = try split[0].toString();
    defer split_serialized.deinit(allocator);
    try std.testing.expectEqualStrings(serialized.items, split_serialized.items);
}
