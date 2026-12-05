// Port of `src/vs/editor/contrib/folding/test/browser/syntaxFold.test.ts`.
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const std = @import("std");
const TestModel = @import("../../../../test/common/port/testSupport.zig").TestModel;
const syntax = @import("../../browser/syntaxRangeProvider.zig");
const regions_mod = @import("../../browser/foldingRanges.zig");
const languages = @import("../../../../common/languages.zig");
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;

const Provider = struct {
    model: *TextModel,
    ranges: []const languages.FoldingRange,

    fn provide(context: *anyopaque, _: std.mem.Allocator, model: ITextModel, _: CancellationToken) !?[]const languages.FoldingRange {
        const self: *Provider = @ptrCast(@alignCast(context));
        return if (model.eql(self.model.interface())) self.ranges else null;
    }

    fn interface(self: *Provider) languages.FoldingRangeProvider {
        return .{ .context = self, .provide_folding_ranges = provide };
    }
};

const Receiver = struct {
    result: anyerror!?regions_mod.FoldingRegions = null,

    fn complete(context: *anyopaque, result: anyerror!?regions_mod.FoldingRegions) void {
        const self: *Receiver = @ptrCast(@alignCast(context));
        self.result = result;
    }
};

test "Syntax folding: Limit by nesting level" {
    const a = std.testing.allocator;
    const lines = [_][]const u8{
        "{", "  A", "  {", "    {", "      B", "    }", "    {", "      A", "      {", "         A", "      }", "      {", "        {", "          {", "             A", "          }", "        }", "      }", "    }", "  }", "}", "{", "  A", "}",
    };
    const text = try std.mem.join(a, "\n", &lines);
    defer a.free(text);
    var fixture = try TestModel.init(a, text, "plaintext");
    defer fixture.deinit();

    const ranges = [_]languages.FoldingRange{
        .{ .start = 1, .end = 20 },
        .{ .start = 3, .end = 19 },
        .{ .start = 4, .end = 5 },
        .{ .start = 7, .end = 18 },
        .{ .start = 9, .end = 10 },
        .{ .start = 12, .end = 17 },
        .{ .start = 13, .end = 16 },
        .{ .start = 14, .end = 15 },
        .{ .start = 22, .end = 23 },
    };
    var provider = Provider{ .model = fixture.model, .ranges = &ranges };
    const cases = [_]struct { limit: usize, expected: []const usize }{
        .{ .limit = 1000, .expected = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 } },
        .{ .limit = 9, .expected = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 } },
        .{ .limit = 8, .expected = &.{ 0, 1, 2, 3, 4, 5, 6, 8 } },
        .{ .limit = 7, .expected = &.{ 0, 1, 2, 3, 4, 5, 8 } },
        .{ .limit = 6, .expected = &.{ 0, 1, 2, 3, 4, 8 } },
        .{ .limit = 5, .expected = &.{ 0, 1, 2, 3, 8 } },
        .{ .limit = 4, .expected = &.{ 0, 1, 2, 8 } },
        .{ .limit = 3, .expected = &.{ 0, 1, 8 } },
        .{ .limit = 2, .expected = &.{ 0, 8 } },
        .{ .limit = 1, .expected = &.{0} },
        .{ .limit = 0, .expected = &.{} },
    };
    for (cases) |case| {
        var receiver = Receiver{};
        const syntax_provider = try syntax.SyntaxRangeProvider.init(a, fixture.model, case.limit, .{ .context = &receiver, .complete = Receiver.complete });
        defer syntax_provider.deinit();
        try syntax_provider.compute(&.{provider.interface()});
        var result = (try receiver.result) orelse return error.ExpectedFoldingRanges;
        defer result.deinit();
        try std.testing.expectEqual(if (case.limit >= ranges.len) null else @as(?usize, case.limit), syntax_provider.reported_limit);
        try std.testing.expectEqual(case.expected.len, result.length());
        for (case.expected, 0..) |index, i| {
            try std.testing.expectEqual(ranges[index].start, result.getStartLineNumber(i));
            try std.testing.expectEqual(ranges[index].end, result.getEndLineNumber(i));
        }
    }
}

const editor_all = @import("../../../../editor.all.zig");
const folding = @import("../../browser/folding.zig");
const Position = @import("../../../../common/core/position.zig").Position;
const Selection = @import("../../../../common/core/selection.zig").Selection;
const window_dispatch = @import("../../../../../base/common/windowDispatch.zig");
const time_compat = @import("../../../../../base/common/timeCompat.zig");

test "Editor: folding survives an edit on the folded start line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try std.testing.expect(try editor.toggleFoldAtViewLine(1));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());

    try editor.setCursorPosition(Position.init(1, 10));
    try editor.insertText("!");
    editor.refreshFoldingIfDirty();

    try std.testing.expectEqual(folding.FoldState.collapsed, editor.foldStateAtModelLine(1));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("class A {!", line.items);
}

test "Editor: folding hides a region and unfolds it again" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    editor.refreshFoldingIfDirty();
    try std.testing.expectEqual(@as(usize, 5), editor.viewLineCount());
    try std.testing.expectEqual(folding.FoldState.expanded, editor.foldStateAtModelLine(1));

    // A caret inside the region is moved to the line before the hidden range.
    try editor.setCursorPosition(Position.init(3, 1));
    try std.testing.expect(try editor.toggleFoldAtViewLine(1));
    try std.testing.expectEqual(folding.FoldState.collapsed, editor.foldStateAtModelLine(1));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    try std.testing.expectEqual(@as(usize, 5), editor.modelLineNumber(2));
    try std.testing.expectEqual(Position.init(1, 1), editor.modelCursorPosition());

    try editor.moveDown(false);
    try std.testing.expectEqual(@as(usize, 5), editor.modelCursorPosition().lineNumber);
    try editor.moveUp(false);
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

    try folding.FoldingController.get(editor).?.unfoldAll();
    try std.testing.expectEqual(@as(usize, 5), editor.viewLineCount());
    try std.testing.expectEqual(folding.FoldState.expanded, editor.foldStateAtModelLine(1));
}

test "Editor: folding is scheduled with the upstream debounce" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var window = window_dispatch.Queue{ .io = std.testing.io };
    editor.attachWindow(&window);
    const now = time_compat.milliTimestamp(std.testing.io);
    // Re-arm with a known "now" so a slow create cannot already have passed
    // the initial 200 ms deadline.
    folding.FoldingController.get(editor).?.triggerFoldingUpdate(now);
    try std.testing.expect(folding.FoldingController.get(editor).?.folding_dirty);
    try std.testing.expectEqual(folding.FoldState.none, editor.foldStateAtModelLine(1));
    _ = window.dispatch(now);
    try std.testing.expect(folding.FoldingController.get(editor).?.folding_dirty);
    while (window.nextTimeout(now + 200, 1) == 0) _ = window.dispatch(now + 200);
    try std.testing.expectEqual(folding.FoldState.expanded, editor.foldStateAtModelLine(1));
    try std.testing.expect(!folding.FoldingController.get(editor).?.folding_dirty);
    try std.testing.expect(folding.FoldingController.get(editor).?.folding_task.at == null);
}

test "Editor: manual fold ranges are created and removed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    editor.refreshFoldingIfDirty();
    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 4, 1)});
    try folding.FoldingController.get(editor).?.createFoldingRangeFromSelection();
    try std.testing.expectEqual(folding.FoldState.collapsed, editor.foldStateAtModelLine(1));
    const folded_count = editor.viewLineCount();
    try std.testing.expect(folded_count < 5);

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 1)});
    try folding.FoldingController.get(editor).?.removeManualFoldingRanges();
    try std.testing.expectEqual(folding.FoldState.expanded, editor.foldStateAtModelLine(1));
    try std.testing.expectEqual(@as(usize, 5), editor.viewLineCount());
}

test "folding rebinds the current language configuration and cancels on model detach" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "a\n  b", "file.txt", 40, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var window = window_dispatch.Queue{ .io = std.testing.io };
    editor.attachWindow(&window);
    const contribution = folding.FoldingController.get(editor).?;
    editor.refreshFoldingIfDirty();
    var config = std.mem.zeroes(@import("../../../../common/languages/languageConfiguration.zig").LanguageConfiguration);
    config.folding = .{ .offSide = true, .markers = null };
    try editor.language_service.registerLanguageConfiguration(editor.languageId(), config);
    try std.testing.expectEqual(true, contribution.foldingRules().offSide.?);
    try std.testing.expect(contribution.folding_task.at != null);

    try editor.setModel(null);
    try std.testing.expect(contribution.state == null);
    try std.testing.expect(contribution.folding_task.at == null);
}
