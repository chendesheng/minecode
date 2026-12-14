// Port of src/vs/editor/contrib/colorPicker/test/browser/colorDetector.test.ts.
const std = @import("std");
const a = std.testing.allocator;
const Features = @import("../../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const all = @import("../../../../editor.all.zig");
const Token = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const languages = @import("../../../../common/languages.zig");
const Model = @import("../../../../common/model.zig").ITextModel;
const Feature = @import("../../browser/defaultDocumentColorProvider.zig").DefaultDocumentColorProviderFeature;
const Detector = @import("../../browser/colorDetector.zig").ColorDetector;

test "ColorDetector: no colors, swatch limit, provider fallback, disable and model detach" {
    var features = Features.init(a);
    defer features.deinit();
    const feature = try Feature.create(a, features.interface());
    defer feature.dispose();
    const editor = try all.createFromText(a, std.testing.io, "", "colors.txt", 80, 20);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.attachLanguageServices(&features, null, null);

    const detector = editor.getContribution(Detector).?;
    try std.testing.expectEqual(0, detector.ids.len);
    try editor.updateOption(.colorDecoratorsLimit, 1);
    try editor.insertText("#ff0000 #00ff00");
    try std.testing.expectEqual(2, detector.limit_reporter.computed);
    try std.testing.expectEqual(1, detector.limit_reporter.limited.?);
    try std.testing.expectEqual(3, detector.ids.len);
    try std.testing.expect(detector.isColorDecoration(detector.ids[2]));
    const options = editor.model.getDecorationOptions(detector.ids[2]).?.before.?;
    try std.testing.expectEqualStrings("\u{a0}", options.content);
    const second = detector.getColorData(.init(1, 11)).?;
    try std.testing.expectEqual(@as(f32, 1), second.color_info.color.green);
    try std.testing.expect(!detector.hasDecorator(second.color_info.range));
    const Empty = struct {
        fn provide(_: *anyopaque, _: std.mem.Allocator, _: Model, _: Token) !?[]const languages.IColorInformation {
            return &.{};
        }
    };
    {
        var provider = feature.provider.interface();
        provider.is_default = false;
        provider.provide_document_colors = Empty.provide;
        const registration = try features.color_provider.register(.{ .language = "*" }, provider);
        defer registration.dispose();
        try std.testing.expectEqual(0, detector.color_datas.count());
        try editor.updateOption(.defaultColorDecorators, .always);
        try std.testing.expectEqual(2, detector.color_datas.count());
    }
    try editor.updateOption(.defaultColorDecorators, .never);
    try std.testing.expectEqual(0, detector.ids.len);
    try editor.updateOption(.defaultColorDecorators, .auto);
    try editor.updateOption(.colorDecorators, false);
    try std.testing.expectEqual(0, detector.ids.len);
    try editor.updateOption(.colorDecorators, true);
    try std.testing.expectEqual(2, detector.color_datas.count());
    try editor.setModel(null);
    try std.testing.expectEqual(0, detector.ids.len);
    const Document = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
    const empty = try Document.createFromText(a, std.testing.io, "plain.txt", "plain", null);
    defer empty.release();
    const colored = try Document.createFromText(a, std.testing.io, "colored.txt", "#ff0000", null);
    defer colored.release();
    try editor.setModel(empty);
    try std.testing.expectEqual(0, detector.color_decorator_ids.count());
    try editor.setModel(colored);
    try std.testing.expectEqual(1, detector.limit_reporter.computed);
    try std.testing.expectEqual(1, detector.color_decorator_ids.count());
    const swatch_id = detector.ids[1];
    try std.testing.expect(editor.model.getDecorationOptions(swatch_id).?.before != null);
    try editor.setModel(empty);
    try std.testing.expect(colored.model.getDecorationOptions(swatch_id) == null);
}
