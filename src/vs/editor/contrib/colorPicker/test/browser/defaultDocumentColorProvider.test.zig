// Port of src/vs/editor/contrib/colorPicker/test/browser/defaultDocumentColorProvider.test.ts.
const std = @import("std");

const Provider = @import("../../browser/defaultDocumentColorProvider.zig").DefaultDocumentColorProvider;
const Color = @import("../../../../common/languages.zig").IColor;
const Range = @import("../../../../common/core/range.zig").Range;
test "DefaultDocumentColorProvider: preserves opacity and returns RGB HSL hex in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = Range.init(1, 2, 1, 9);
    const cases = [_]struct { c: Color, expected: [3][]const u8 }{
        .{ .c = .{ .red = 1, .green = 0, .blue = 0, .alpha = 1 }, .expected = .{ "rgb(255, 0, 0)", "hsl(0, 100%, 50%)", "#ff0000" } },
        .{ .c = .{ .red = 0, .green = 0, .blue = 0, .alpha = 0 }, .expected = .{ "rgba(0, 0, 0, 0)", "hsla(0, 0%, 0%, 0.00)", "#00000000" } },
        .{ .c = .{ .red = 0.67, .green = 0, .blue = 0, .alpha = 0.67 }, .expected = .{ "rgba(171, 0, 0, 0.67)", "hsla(0, 100%, 34%, 0.67)", "#ab0000ab" } },
        .{ .c = .{ .red = 0.5, .green = 0.5, .blue = 0.5, .alpha = 0.5 }, .expected = .{ "rgba(128, 128, 128, 0.5)", "hsla(0, 0%, 50%, 0.50)", "#80808080" } },
    };
    for (cases) |case| {
        const items = try Provider.presentations(arena.allocator(), .{ .color = case.c, .range = r });
        try std.testing.expectEqual(3, items.len);
        for (items, case.expected) |item, label| {
            try std.testing.expectEqualStrings(label, item.label);
            try std.testing.expectEqualStrings(label, item.text_edit.?.text);
            try std.testing.expectEqual(r, item.text_edit.?.range);
        }
    }
    const solid = try Provider.presentations(arena.allocator(), .{ .color = .{ .red = 0.58, .green = 0.36, .blue = 0.65, .alpha = 1 }, .range = r });
    try std.testing.expectEqualStrings("#945ca6", solid[2].label);
}
