// Port of `src/vs/editor/contrib/colorPicker/browser/defaultDocumentColorProvider.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const languages = @import("../../../common/languages.zig");
const Color = @import("../../../../base/common/color.zig").Color;
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Model = @import("../../../common/model.zig").ITextModel;
const Allocator = std.mem.Allocator;

pub fn fromInfo(c: languages.IColor) Color {
    return .{ .r = channel(c.red), .g = channel(c.green), .b = channel(c.blue), .a = @round(std.math.clamp(c.alpha, 0, 1) * 1000) / 1000 };
}
fn channel(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}
pub const DefaultDocumentColorProvider = struct {
    pub fn interface(self: *@This()) languages.DocumentColorProvider {
        return .{ .context = self, .is_default = true, .provide_document_colors = provideDocumentColors, .provide_color_presentations = provideColorPresentations };
    }
    fn provideDocumentColors(_: *anyopaque, a: Allocator, m: Model, token: Token) !?[]const languages.IColorInformation {
        try token.throwIfCancellationRequested();
        return try @import("../../../common/services/editorWebWorker.zig").computeDefaultDocumentColors(a, m);
    }
    fn provideColorPresentations(_: *anyopaque, a: Allocator, _: Model, info: languages.IColorInformation, _: Token) !?[]const languages.IColorPresentation {
        return try presentations(a, info);
    }
    pub fn presentations(a: Allocator, info: languages.IColorInformation) ![]const languages.IColorPresentation {
        const c = fromInfo(info.color);
        const h = c.hsla();
        const s = @round(h.s * 100);
        const l = @round(h.l * 100);
        const rgb = if (c.a == 1) try std.fmt.allocPrint(a, "rgb({d}, {d}, {d})", .{ c.r, c.g, c.b }) else try std.fmt.allocPrint(a, "rgba({d}, {d}, {d}, {d})", .{ c.r, c.g, c.b, @round(c.a * 100) / 100 });
        const hsl = if (c.a == 1) try std.fmt.allocPrint(a, "hsl({d}, {d}%, {d}%)", .{ h.h, s, l }) else try std.fmt.allocPrint(a, "hsla({d}, {d}%, {d}%, {d:.2})", .{ h.h, s, l, c.a });
        const hex = if (c.a == 1) try c.toCssString(a) else try c.toHexString(a);
        _ = std.ascii.lowerString(hex, hex);
        const items = try a.alloc(languages.IColorPresentation, 3);
        for (items, [_][]const u8{ rgb, hsl, hex }) |*item, label| item.* = .{ .label = label, .text_edit = .{ .range = info.range, .text = label } };
        return items;
    }
};
pub const DefaultDocumentColorProviderFeature = struct {
    allocator: Allocator,
    provider: DefaultDocumentColorProvider = .{},
    registration: @import("../../../../base/common/lifecycle.zig").IDisposable,
    pub fn create(a: Allocator, features: @import("../../../common/services/languageFeatures.zig").ILanguageFeaturesService) !*@This() {
        const self = try a.create(@This());
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .registration = undefined };
        self.registration = try features.color_provider.register(.{ .language = "*" }, self.provider.interface());
        return self;
    }
    pub fn dispose(self: *@This()) void {
        self.registration.dispose();
        self.allocator.destroy(self);
    }
};
