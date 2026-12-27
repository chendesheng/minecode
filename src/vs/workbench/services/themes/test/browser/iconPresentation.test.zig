// Terminal presentation tests: Nerd Font glyph selection, artwork overrides,
// product icon theme precedence and the plain fallback. The inventory choices
// come from the upstream codicon catalog.

const std = @import("std");
const presentation_mod = @import("../../browser/iconPresentation.zig");
const product = @import("../../browser/productIconThemeData.zig");
const icon_registry = @import("../../../../../platform/theme/common/iconRegistry.zig");
const codicons = @import("../../../../../base/common/codicons.zig");

const IconRegistry = icon_registry.IconRegistry;
const IconPresentation = presentation_mod.IconPresentation;
const Icon = presentation_mod.Icon;
const ProductIconThemeData = product.ProductIconThemeData;

fn fixture(registry: *IconRegistry) !void {
    try registry.seedCatalog();
    _ = try registry.registerIcon("refactor-preview-view-icon", .{ .theme_icon = codicons.Codicon.lightbulb }, "View icon of the refactor preview view.");
    _ = try registry.registerIcon("checkbox-checked", .{ .theme_icon = codicons.Codicon.check }, "Checked item.");
}

test "nerd mode draws the codicon character" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    const icons = IconPresentation{ .registry = &registry };

    const refactor_preview = Icon.init(.{ .id = "refactor-preview-view-icon" }, "≋");
    try std.testing.expectEqualStrings("\u{ea61}", icons.resolve(refactor_preview));
}

test "plain mode draws the inventory fallback" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    const icons = IconPresentation{ .registry = &registry, .font_mode = .plain };

    const refactor_preview = Icon.init(.{ .id = "refactor-preview-view-icon" }, "≋");
    try std.testing.expectEqualStrings("≋", icons.resolve(refactor_preview));
}

test "artwork override replaces the built-in character for that use" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    const icons = IconPresentation{ .registry = &registry };

    const checkbox = Icon.init(.{ .id = "checkbox-checked" }, "☑").withNerdArtwork("\u{f0135}");
    try std.testing.expectEqualStrings("\u{f0135}", icons.resolve(checkbox));

    // A different use of the same registration keeps its own artwork.
    const commit = Icon.init(.{ .id = "checkbox-checked" }, "✓");
    try std.testing.expectEqualStrings("\u{eab2}", icons.resolve(commit));
}

test "namespace symbols use code braces only for the default Nerd Font icon" {
    const SymbolKinds = @import("../../../../../editor/common/languages.zig").SymbolKinds;
    const SymbolKind = @import("../../../../../editor/common/standalone/standaloneEnums.zig").SymbolKind;
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    var icons = IconPresentation{ .registry = &registry, .product_theme = &theme };

    const namespace = SymbolKinds.terminalIcon(@backingInt(SymbolKind.Namespace));
    try std.testing.expectEqualStrings("\u{f0169}", icons.resolve(namespace));
    try theme.setIconDefinition("symbol-namespace", .{ .font_character = "\\eb13" });
    try std.testing.expectEqualStrings("\u{eb13}", icons.resolve(namespace));
    icons.font_mode = .plain;
    try std.testing.expectEqualStrings("N", icons.resolve(namespace));
}

test "a direct product theme override wins over artwork" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try theme.setIconDefinition("checkbox-checked", .{ .font_character = "\\eb13" });
    const icons = IconPresentation{ .registry = &registry, .product_theme = &theme };

    const checkbox = Icon.init(.{ .id = "checkbox-checked" }, "☑").withNerdArtwork("\u{f0135}");
    try std.testing.expectEqualStrings("\u{eb13}", icons.resolve(checkbox));
}

test "an inherited product theme override wins over artwork" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try theme.setIconDefinition("lightbulb", .{ .font_character = "\\eb13" });
    const icons = IconPresentation{ .registry = &registry, .product_theme = &theme };

    try std.testing.expectEqualStrings("\u{eb13}", icons.resolve(Icon.init(.{ .id = "refactor-preview-view-icon" }, "≋")));
}

test "custom icon fonts fall back because the terminal cannot load them" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try theme.setIconDefinition("refactor-preview-view-icon", .{
        .font = .{ .id = "pi-test", .definition = .{} },
        .font_character = "\\e000",
    });
    const icons = IconPresentation{ .registry = &registry, .product_theme = &theme };

    try std.testing.expectEqualStrings("≋", icons.resolve(Icon.init(.{ .id = "refactor-preview-view-icon" }, "≋")));
}

test "unknown icons use artwork and then the fallback" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const icons = IconPresentation{ .registry = &registry, .font_mode = .nerd };

    try std.testing.expectEqualStrings("?", icons.resolve(Icon.init(.{ .id = "missing" }, "?")));
    try std.testing.expectEqualStrings("\u{f0135}", icons.resolve(Icon.init(.{ .id = "missing" }, "?").withNerdArtwork("\u{f0135}")));
}

test "the presenter interface resolves through the concrete presentation" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var icons = IconPresentation{ .registry = &registry };
    const presenter = icons.interface();
    try std.testing.expectEqualStrings("\u{ea61}", presenter.resolveIcon(Icon.init(.{ .id = "refactor-preview-view-icon" }, "≋")));

    icons.font_mode = .plain;
    try std.testing.expectEqualStrings("≋", presenter.resolveIcon(Icon.init(.{ .id = "refactor-preview-view-icon" }, "≋")));
}
