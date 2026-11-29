// Untitled model identity and initial contents for
// `src/vs/workbench/services/untitled/test/browser/untitledTextEditor.test.ts`.
const std = @import("std");
const Untitled = @import("../../common/untitledTextEditorService.zig").UntitledTextEditorService;
const Resolver = @import("../../../textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
const Window = @import("../../../../../base/common/windowDispatch.zig").Queue;

test "UntitledTextEditor: unique unnamed models preserve initial content and language" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var window: Window = .{ .io = io };
    var models = Resolver.init(a, io, &window);
    defer models.deinit();
    var service: Untitled = .{};
    const language = try a.dupe(u8, "markdown");
    var first = try service.create(a, models.interface(), "# Tool report", language);
    a.free(language);
    defer first.dispose();
    var replacement_host: Untitled = .{};
    var second = try replacement_host.create(a, models.interface(), "another report", "plaintext");
    defer second.dispose();
    try std.testing.expectEqualStrings("untitled", first.object.textEditorModel.uri().scheme);
    try std.testing.expectEqualStrings("/Untitled-1", first.object.textEditorModel.uri().path.raw);
    try std.testing.expectEqualStrings("/Untitled-2", second.object.textEditorModel.uri().path.raw);
    try std.testing.expectEqualStrings("markdown", first.object.getLanguageId());
    const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
    const view = try Editor.createViewFromDocument(Resolver.documentOf(first), 40, 10, .{});
    defer {
        view.deinit();
        a.destroy(view);
    }
    try std.testing.expectEqualStrings("markdown", view.languageId());
    {
        const line = try first.object.textEditorModel.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("# Tool report", line.items);
    }
    try std.testing.expect(Resolver.documentOf(first).isDirty());
    {
        const line = try second.object.textEditorModel.getLineContent(1);
        defer line.deinit();
        try std.testing.expectEqualStrings("another report", line.items);
    }
}
