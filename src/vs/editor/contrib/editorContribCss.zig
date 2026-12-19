//! Stylesheet registration for `src/vs/editor/contrib/`.
//!
//! The core editor registry (`editor/browser/editorCss.zig`) owns only the
//! sheets under `editor/browser` that its view parts consume. Contribution
//! sheets are registered here, so `editor/browser` does not import
//! `editor/contrib`. The composition roots (`workbenchCss`, the terminal view)
//! register both modules for a document.
const std = @import("std");
const ui = @import("ui");

pub const suggest = @import("suggest/browser/media/suggest_css.zig");
pub const codelens = @import("codelens/browser/codelensWidget_css.zig");
pub const zone_widget = @import("zoneWidget/browser/zoneWidget_css.zig");
pub const peek_view = @import("peekView/browser/media/peekViewWidget_css.zig");
pub const references_widget = @import("gotoSymbol/browser/peek/referencesWidget_css.zig");
pub const rename = @import("rename/browser/renameWidget_css.zig");
pub const parameter_hints = @import("parameterHints/browser/parameterHints_css.zig");
pub const hover = @import("hover/browser/hover_css.zig");
pub const post_edit = @import("dropOrPasteInto/browser/postEditWidget_css.zig");
pub const light_bulb = @import("codeAction/browser/lightBulbWidget_css.zig");
pub const message = @import("message/browser/messageController_css.zig");
pub const goto_error = @import("gotoError/browser/media/gotoErrorWidget_css.zig");

/// Registers every contribution sheet. Safe to call once per document and
/// alongside `editorCss.register`.
pub fn register(doc: *ui.Document) !void {
    _ = try doc.registerSheet(@import("placeholderText/browser/placeholderText_css.zig").sheet);
    _ = try doc.registerSheet(@import("middleScroll/browser/middleScroll_css.zig").sheet);
    _ = try doc.registerSheet(@import("dnd/browser/dnd_css.zig").sheet);
    _ = try doc.registerSheet(@import("floatingMenu/browser/floatingMenu_css.zig").sheet);
    _ = try doc.registerSheet(@import("unicodeHighlighter/browser/bannerController_css.zig").sheet);
    _ = try doc.registerSheet(@import("colorPicker/browser/colorPicker_css.zig").sheet);
    _ = try doc.registerSheet(suggest.sheet);
    _ = try doc.registerSheet(codelens.sheet);
    _ = try doc.registerSheet(zone_widget.sheet);
    _ = try doc.registerSheet(peek_view.sheet);
    _ = try doc.registerSheet(hover.sheet);
    _ = try doc.registerSheet(parameter_hints.sheet);
    _ = try doc.registerSheet(rename.sheet);
    _ = try doc.registerSheet(light_bulb.sheet);
    _ = try doc.registerSheet(message.sheet);
    _ = try doc.registerSheet(post_edit.sheet);
    _ = try doc.registerSheet(goto_error.sheet);
    _ = try doc.registerSheet(references_widget.sheet);
}

/// Standalone and shared workbench documents use the same contribution
/// sheets. Replace each themed range in place when the color theme changes.
pub fn registerTheme(doc: *ui.Document, theme: ?@import("../../platform/theme/common/themeService.zig").IColorTheme) !void {
    try hover.registerTheme(doc, @import("../common/editorTheme.zig").hoverTheme(theme));
    inline for (.{ parameter_hints, rename, light_bulb, message, post_edit }) |module| {
        try module.registerTheme(doc, module.resolveTheme(theme));
    }
}

test "editor contrib css: sheets register into disjoint class ranges" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    try register(&doc);

    try std.testing.expect(doc.classStyle(@import("placeholderText/browser/placeholderText_css.zig").base) != null);
    try std.testing.expect(doc.classStyle(@import("middleScroll/browser/middleScroll_css.zig").base) != null);
    try std.testing.expect(doc.classStyle(@import("dnd/browser/dnd_css.zig").base) != null);
    try std.testing.expect(doc.classStyle(@import("floatingMenu/browser/floatingMenu_css.zig").base) != null);
    try std.testing.expect(doc.classStyle(@import("unicodeHighlighter/browser/bannerController_css.zig").base) != null);
    try std.testing.expect(doc.classStyle(@import("colorPicker/browser/colorPicker_css.zig").base) != null);
    try std.testing.expectEqual(ui.Display.flex, doc.classStyle(@backingInt(suggest.Class.suggest_widget)).?.display.?);
    try std.testing.expectEqual(ui.Visibility.hidden, doc.classStyle(@backingInt(suggest.Class.read_more)).?.visibility.?);
    try std.testing.expect(codelens.base < zone_widget.base and zone_widget.base < peek_view.base);
    try std.testing.expectEqual(ui.Position.absolute, doc.classStyle(@backingInt(zone_widget.Class.zone_widget)).?.position.?);
    try std.testing.expectEqual(ui.Display.flex, doc.classStyle(@backingInt(peek_view.Class.head)).?.display.?);
    try std.testing.expectEqual(ui.Display.flex, doc.classStyle(@backingInt(references_widget.Class.reference_file)).?.display.?);
    try std.testing.expectEqual(ui.Pointer.pointer, doc.classStyle(@backingInt(goto_error.Class.filename)).?.pointer.?);
    try std.testing.expect(hover.base < light_bulb.base and light_bulb.base < message.base);
    try std.testing.expectEqual(ui.WhiteSpace.pre_wrap, doc.classStyle(@backingInt(message.Class.message)).?.white_space.?);

    const color = ui.Color{ .r = 5, .g = 6, .b = 7 };
    try std.testing.expectEqual(ui.Pointer.pointer, doc.classStyle(post_edit.base).?.pointer.?);
    try post_edit.registerTheme(&doc, .{ .hover = color });
    try std.testing.expectEqual(color, doc.classStyle(@backingInt(post_edit.Class.hover)).?.background.?);
    try hover.registerTheme(&doc, .{ .background = color });
    try std.testing.expectEqual(color, doc.classStyle(@backingInt(hover.Class.monaco_hover)).?.background.?);

    try light_bulb.registerTheme(&doc, .{ .ai = color });
    try std.testing.expectEqual(color, doc.classStyle(@backingInt(light_bulb.Class.codicon_sparkle_filled)).?.color.?);
}
