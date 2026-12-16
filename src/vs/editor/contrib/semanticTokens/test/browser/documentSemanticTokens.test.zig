// Port of `src/vs/editor/contrib/semanticTokens/test/browser/documentSemanticTokens.test.ts`.
// Dispatch the scheduled request directly on the test window queue in place
// of browser fake timers.
const std = @import("std");
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const Color = @import("../../../../../base/common/color.zig").Color;
const Queue = @import("../../../../../base/common/windowDispatch.zig").Queue;
const theme = @import("../../../../../platform/theme/common/themeService.zig");
const languages = @import("../../../../common/languages.zig");
const Registry = @import("../../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(languages.DocumentSemanticTokensProvider);
const Model = @import("../../../../common/services/resolverService.zig").IResolvedTextEditorModel;
const Feature = @import("../../browser/documentSemanticTokens.zig").DocumentSemanticTokensFeature;

const Themes = struct {
    const palette = [_]Color{ .black, .{ .r = 8, .g = 17, .b = 35, .a = 255 }, .{ .r = 247, .g = 51, .b = 70, .a = 255 } };
    fn tokenColor(_: *anyopaque, index: u32) ?Color {
        return if (index < palette.len) palette[index] else null;
    }
    foreground: u32 = 1,
    change: Emitter(void),

    fn interface(self: *Themes) theme.IThemeService {
        return .{ .context = self, .get_color_theme = current, .on_did_color_theme_change = &self.change };
    }
    fn current(context: *anyopaque) theme.IColorTheme {
        return .{ .theme_type = .DARK, .label = "test", .context = context, .semanticHighlighting = true, .vtable = &.{
            .getColor = color,
            .getTokenColor = tokenColor,
            .defines = defines,
            .getTokenStyleMetadata = style,
        } };
    }
    fn color(_: *anyopaque, _: []const u8, _: bool) ?Color {
        return null;
    }
    fn defines(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    fn style(context: *anyopaque, _: []const u8, _: []const []const u8, _: []const u8) ?theme.ITokenStyle {
        const self: *Themes = @ptrCast(@alignCast(context));
        return .{ .foreground = self.foreground };
    }
};

const Provider = struct {
    calls: u32 = 0,
    last_id: ?u32 = null,
    released: ?u32 = null,

    fn request(context: *anyopaque, allocator: std.mem.Allocator, _: @import("../../../../common/model.zig").ITextModel, last_id: ?u32, callback: languages.SemanticTokensCallback) !@import("../../../../../base/common/lifecycle.zig").IDisposable {
        const self: *Provider = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.last_id = last_id;
        callback.complete(callback.context, .{ .allocator = allocator, .id = self.calls, .payload = .{ .full = try allocator.dupe(u32, &.{ 0, 0, 5, 0, 0 }) } });
        return .none;
    }

    fn release(context: *anyopaque, id: u32) void {
        const self: *Provider = @ptrCast(@alignCast(context));
        self.released = id;
    }
};

test "DocumentSemanticTokensFeature: theme changes clear semantic tokens and refetch with the new styling" {
    const a = std.testing.allocator;
    var fixture = try @import("../../../../test/common/port/testSupport.zig").TestModel.init(a, "Hello world", "testMode");
    defer fixture.deinit();
    const tokens = @import("../../../../common/tokenizationRegistry.zig").TokenizationRegistry;
    const old = tokens.instance.getColorMap();
    defer if (old) |map| tokens.instance.setColorMap(map) else tokens.instance.clearColorMap();
    tokens.instance.setColorMap(&Themes.palette);
    var themes = Themes{ .change = .init(a) };
    defer themes.change.deinit();
    var window = Queue{ .io = std.testing.io };
    var added = Emitter(Model).init(a);
    defer added.deinit();
    var removed = Emitter(Model).init(a);
    defer removed.deinit();
    var disposing = Emitter(void).init(a);
    defer disposing.deinit();
    const Models = struct {
        fn find(_: *anyopaque, _: std.Uri) ?Model {
            return null;
        }
        fn empty(_: *anyopaque, _: std.mem.Allocator) ![]Model {
            return &.{};
        }
    };
    var provider: Provider = .{};
    var registry = Registry.init(a);
    defer registry.deinit();
    _ = try registry.register(.{ .language = "testMode" }, .{
        .context = &provider,
        .legend = .{ .token_types = &.{"class"}, .token_modifiers = &.{} },
        .request_document_semantic_tokens = Provider.request,
        .release_document_semantic_tokens = Provider.release,
    });
    const feature = try Feature.create(a, .{
        .context = &fixture,
        .get_model = Models.find,
        .get_models = Models.empty,
        .on_model_added = &added,
        .on_model_removed = &removed,
    }, &registry, &window, null, null, themes.interface());
    defer feature.dispose();
    const model = fixture.model;
    try added.fire(.{ .context = &fixture, .textEditorModel = model, .onWillDispose = &disposing, .readonly = false });
    for (1..3) |id| {
        if (id == 2) {
            themes.foreground = 2;
            try themes.change.fire({});
            try std.testing.expect(!model.hasCompleteSemanticTokens());
            try std.testing.expectEqual(@as(?u32, 1), provider.released);
        }
        try std.testing.expect(window.dispatch(std.math.maxInt(i64)));
        try std.testing.expectEqual(id, provider.calls);
        try std.testing.expect(provider.last_id == null);
        try std.testing.expect(model.hasCompleteSemanticTokens());
        var line = try model.tokenization().getLineTokens(1);
        defer line.deinit();
        try std.testing.expectEqual(id, line.getMetadata(0).foreground);
    }
    feature.shutdown();
    try std.testing.expect(!themes.change.hasListeners());
    try std.testing.expectEqual(@as(?u32, 2), provider.released);
    try std.testing.expect(!window.dispatch(std.math.maxInt(i64)));
}
