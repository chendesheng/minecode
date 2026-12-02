// Port of the resolution contract in
// `src/vs/workbench/services/themes/browser/productIconThemeData.ts`.

const std = @import("std");
const product = @import("../../browser/productIconThemeData.zig");
const icon_registry = @import("../../../../../platform/theme/common/iconRegistry.zig");
const codicons = @import("../../../../../base/common/codicons.zig");
const themables = @import("../../../../../base/common/themables.zig");

const IconRegistry = icon_registry.IconRegistry;
const ProductIconThemeData = product.ProductIconThemeData;

fn fixture(registry: *IconRegistry) !void {
    try registry.seedCatalog();
    _ = try registry.registerIcon("refactor-preview-view-icon", .{ .theme_icon = codicons.Codicon.lightbulb }, "View icon of the refactor preview view.");
}

test "built-in definition is returned when the theme has no override" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();

    const interface = registry.interface();
    const resolved = theme.getIcon(registry.getIcon("refactor-preview-view-icon").?, &interface).?;
    try std.testing.expect(!resolved.from_theme);
    try std.testing.expectEqualStrings("\u{ea61}", resolved.definition.font_character);
}

test "direct feature override wins" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try theme.setIconDefinition("refactor-preview-view-icon", .{ .font_character = "\\eb13" });

    const interface = registry.interface();
    const resolved = theme.getIcon(registry.getIcon("refactor-preview-view-icon").?, &interface).?;
    try std.testing.expect(resolved.from_theme);
    try std.testing.expectEqualStrings("\u{eb13}", resolved.definition.font_character);
}

test "inherited override on the default codicon applies" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try theme.setIconDefinition("lightbulb", .{ .font_character = "\\eb13" });

    const interface = registry.interface();
    const resolved = theme.getIcon(registry.getIcon("refactor-preview-view-icon").?, &interface).?;
    try std.testing.expect(resolved.from_theme);
    try std.testing.expectEqualStrings("\u{eb13}", resolved.definition.font_character);
}

test "a missing referenced id yields no definition" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    _ = try registry.registerIcon("broken", .{ .theme_icon = themables.ThemeIcon{ .id = "does-not-exist" } }, null);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();

    const interface = registry.interface();
    try std.testing.expect(theme.getIcon(registry.getIcon("broken").?, &interface) == null);
}

test "a theme definition keeps its custom font" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try fixture(&registry);
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try theme.setIconDefinition("refactor-preview-view-icon", .{
        .font = .{ .id = "pi-test", .definition = .{} },
        .font_character = "\\e000",
    });

    const interface = registry.interface();
    const resolved = theme.getIcon(registry.getIcon("refactor-preview-view-icon").?, &interface).?;
    try std.testing.expect(resolved.from_theme);
    try std.testing.expectEqualStrings("pi-test", resolved.definition.font.?.id);
    try std.testing.expectEqualStrings("\u{e000}", resolved.definition.font_character);
}

test "setIconDefinition replaces and owns its data" {
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try theme.setIconDefinition("icon", .{ .font_character = "\\ea61" });
    try theme.setIconDefinition("icon", .{ .font_character = "\\ea62" });
    const definition = theme.icon_definitions.get("icon").?;
    try std.testing.expectEqualStrings("\u{ea62}", definition.font_character);
    try std.testing.expectEqual(@as(usize, 1), theme.icon_definitions.count());
}

test "invalid font characters are rejected" {
    var theme = ProductIconThemeData.init(std.testing.allocator);
    defer theme.deinit();
    try std.testing.expectError(error.InvalidFontCharacter, theme.setIconDefinition("icon", .{ .font_character = "" }));
    try std.testing.expectError(error.InvalidFontCharacter, theme.setIconDefinition("icon", .{ .font_character = "\\zz" }));
    try std.testing.expectEqual(@as(usize, 0), theme.icon_definitions.count());
}
