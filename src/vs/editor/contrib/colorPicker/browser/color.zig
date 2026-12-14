// Port of `src/vs/editor/contrib/colorPicker/browser/color.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const languages = @import("../../../common/languages.zig");
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Mode = @import("../../../common/config/editorOptions.zig").DefaultColorDecorators;
const Model = @import("../../../common/model/textModel.zig").TextModel;
const Provider = languages.DocumentColorProvider;
const Registry = @import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(Provider);
pub const IColorData = struct { color_info: languages.IColorInformation, provider: Provider };
pub const IExtColorData = struct { range: @import("../../../common/core/range.zig").Range, color: [4]f32 };
const Presentation = languages.IColorPresentation;
fn collect(comptime T: type, a: std.mem.Allocator, p: Provider, m: *Model, t: Token, list: *std.ArrayList(T), input: ?languages.IColorInformation) !bool {
    if (T == Presentation) {
        const items = try p.provide_color_presentations(p.context, a, m.interface(), input.?, t) orelse return false;
        try list.appendSlice(a, items);
    } else {
        const items = try p.provide_document_colors(p.context, a, m.interface(), t) orelse return false;
        try t.throwIfCancellationRequested();
        for (items) |info| {
            if (T == IExtColorData) {
                const c = info.color;
                try list.append(a, .{ .range = info.range, .color = .{ c.red, c.green, c.blue, c.alpha } });
            } else try list.append(a, .{ .provider = p, .color_info = info });
        }
    }
    return true;
}
pub fn getColors(a: std.mem.Allocator, registry: *Registry, m: *Model, t: Token, mode: Mode) ![]const IColorData {
    return findColorData(IColorData, a, registry, m, t, mode, null);
}
pub fn findColorData(comptime T: type, a: std.mem.Allocator, registry: *Registry, m: *Model, t: Token, mode: Mode, input: ?languages.IColorInformation) ![]const T {
    const ordered = try registry.orderedWithSelectors(a, m, false);
    var fallback: ?Registry.OrderedProvider = null;
    var valid = false;
    var list: std.ArrayList(T) = .empty;
    var i = ordered.len;
    while (i > 0) {
        i -= 1;
        try t.throwIfCancellationRequested();
        if (!registry.hasRegistration(ordered[i].registration_time)) continue;
        const p = ordered[i].provider;
        if (mode != .always and p.is_default) fallback = ordered[i] else if (collect(T, a, p, m, t, &list, input) catch continue) {
            valid = true;
        }
    }
    if (!valid and mode != .never) if (fallback) |p| {
        try t.throwIfCancellationRequested();
        if (registry.hasRegistration(p.registration_time)) _ = try collect(T, a, p.provider, m, t, &list, input);
    };
    return list.items;
}
