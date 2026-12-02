// Port of the registry contracts in
// `src/vs/platform/theme/common/iconRegistry.ts` that the terminal keeps:
// catalog seeding, duplicate registration, lookup/enumeration, deregistration,
// icon fonts and the change event.

const std = @import("std");
const icon_registry = @import("../../common/iconRegistry.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const themables = @import("../../../../base/common/themables.zig");

const IconRegistry = icon_registry.IconRegistry;
const ThemeIcon = themables.ThemeIcon;

fn counter(_: void, context: *usize) anyerror!void {
    context.* += 1;
}

test "seedCatalog registers every codicon font character" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.seedCatalog();

    try std.testing.expectEqual(codicons.getCodiconFontCharacters().len, registry.getIcons().len);
    const lightbulb = registry.getIcon("lightbulb").?;
    try std.testing.expect(lightbulb.description == null);
    const definition = switch (lightbulb.defaults) {
        .definition => |value| value,
        .theme_icon => return error.UnexpectedThemeIcon,
    };
    try std.testing.expectEqualStrings("\u{ea61}", definition.font_character);
    try std.testing.expect(definition.font == null);
}

test "registerIcon returns the existing contribution and keeps defaults" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    var fired: usize = 0;
    _ = try registry.on_did_change.listen(&fired, counter);

    const first = try registry.registerIcon("test.icon", .{ .theme_icon = codicons.Codicon.add }, null);
    try std.testing.expectEqualStrings("test.icon", first.id);
    try std.testing.expectEqual(@as(usize, 1), fired);

    const duplicate = try registry.registerIcon("test.icon", .{ .theme_icon = codicons.Codicon.close }, null);
    try std.testing.expectEqualStrings("test.icon", duplicate.id);
    try std.testing.expectEqual(@as(usize, 1), fired);
    const contribution = registry.getIcon("test.icon").?;
    try std.testing.expectEqual(codicons.Codicon.add, switch (contribution.defaults) {
        .theme_icon => |icon| icon,
        .definition => return error.UnexpectedDefinition,
    });
}

test "registerIcon fills a missing description and fires once" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    _ = try registry.registerIcon("test.icon", .{ .theme_icon = codicons.Codicon.add }, null);
    var fired: usize = 0;
    _ = try registry.on_did_change.listen(&fired, counter);

    _ = try registry.registerIcon("test.icon", .{ .theme_icon = codicons.Codicon.add }, "Test icon.");
    try std.testing.expectEqualStrings("Test icon.", registry.getIcon("test.icon").?.description.?);
    try std.testing.expectEqual(@as(usize, 1), fired);

    _ = try registry.registerIcon("test.icon", .{ .theme_icon = codicons.Codicon.add }, "Other description.");
    try std.testing.expectEqualStrings("Test icon.", registry.getIcon("test.icon").?.description.?);
    try std.testing.expectEqual(@as(usize, 1), fired);
}

test "deregisterIcon removes and fires even for a missing id" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    _ = try registry.registerIcon("test.icon", .{ .theme_icon = codicons.Codicon.add }, null);
    var fired: usize = 0;
    _ = try registry.on_did_change.listen(&fired, counter);

    try registry.deregisterIcon("test.icon");
    try std.testing.expect(registry.getIcon("test.icon") == null);
    try std.testing.expectEqual(@as(usize, 0), registry.getIcons().len);
    try std.testing.expectEqual(@as(usize, 1), fired);

    try registry.deregisterIcon("test.icon");
    try std.testing.expectEqual(@as(usize, 2), fired);
}

test "getDefinition follows ThemeIcon defaults and stops at a missing id" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    _ = try registry.registerIcon("leaf", .{ .definition = .{ .font_character = "\u{ea61}" } }, null);
    _ = try registry.registerIcon("middle", .{ .theme_icon = ThemeIcon{ .id = "leaf" } }, null);
    _ = try registry.registerIcon("top", .{ .theme_icon = ThemeIcon{ .id = "middle" } }, null);
    _ = try registry.registerIcon("broken", .{ .theme_icon = ThemeIcon{ .id = "missing" } }, null);

    const interface = registry.interface();
    try std.testing.expectEqualStrings("\u{ea61}", icon_registry.IconContribution.getDefinition(registry.getIcon("top").?, &interface).?.font_character);
    try std.testing.expect(icon_registry.IconContribution.getDefinition(registry.getIcon("broken").?, &interface) == null);
}

test "icon fonts keep the first definition" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const first = try registry.registerIconFont("pi-test", .{ .src = &.{.{ .location = "file:///test.woff", .format = "woff" }} });
    const second = try registry.registerIconFont("pi-test", .{ .src = &.{.{ .location = "file:///other.woff", .format = "woff" }} });
    try std.testing.expect(first == second);
    try std.testing.expectEqualStrings("file:///test.woff", registry.getIconFont("pi-test").?.definition.src[0].location);

    registry.deregisterIconFont("pi-test");
    try std.testing.expect(registry.getIconFont("pi-test") == null);
}

test "parseFontCharacter decodes escapes and literal text" {
    try std.testing.expectEqual(@as(?u21, 0xea61), icon_registry.parseFontCharacter("\\ea61"));
    try std.testing.expectEqual(@as(?u21, 'A'), icon_registry.parseFontCharacter("A"));
    try std.testing.expectEqual(@as(?u21, 0xF0135), icon_registry.parseFontCharacter("\\f0135"));
    try std.testing.expectEqual(@as(?u21, null), icon_registry.parseFontCharacter("\\zz"));
    try std.testing.expectEqual(@as(?u21, null), icon_registry.parseFontCharacter(""));
    try std.testing.expectEqual(@as(?u21, null), icon_registry.parseFontCharacter("\\110000"));
}

test "interface exposes the concrete registry" {
    var registry = IconRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const interface = registry.interface();
    _ = try interface.register_icon(interface.context, "test.icon", .{ .theme_icon = codicons.Codicon.add }, "Test.");
    try std.testing.expectEqualStrings("Test.", interface.get_icon(interface.context, "test.icon").?.description.?);
    try std.testing.expectEqual(@as(usize, 1), interface.get_icons(interface.context).len);
    try interface.deregister_icon(interface.context, "test.icon");
    try std.testing.expect(interface.get_icon(interface.context, "test.icon") == null);
    try std.testing.expect(interface.on_did_change(interface.context) == &registry.on_did_change);
}
