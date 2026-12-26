// Port of `src/vs/editor/contrib/symbolIcons/browser/symbolIcons.ts` and the
// symbol-kind color rules of `symbolIcons.css`.
//
// Terminal adaptation: the browser colors the icon element through the
// `.codicon-symbol-*` CSS classes. The terminal renderer has no stylesheet;
// `languages.SymbolIconColors` owns the shared class-to-color-id mapping so
// every workbench layer can resolve it through its theme palette.

const std = @import("std");
const colors = @import("../../../../platform/theme/common/colorUtils.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const SymbolIconColors = @import("../../../common/languages.zig").SymbolIconColors;

pub const array_foreground = SymbolIconColors.array_foreground;
pub const boolean_foreground = SymbolIconColors.boolean_foreground;
pub const class_foreground = SymbolIconColors.class_foreground;
pub const color_foreground = SymbolIconColors.color_foreground;
pub const constant_foreground = SymbolIconColors.constant_foreground;
pub const constructor_foreground = SymbolIconColors.constructor_foreground;
pub const enumerator_foreground = SymbolIconColors.enumerator_foreground;
pub const enumerator_member_foreground = SymbolIconColors.enumerator_member_foreground;
pub const event_foreground = SymbolIconColors.event_foreground;
pub const field_foreground = SymbolIconColors.field_foreground;
pub const file_foreground = SymbolIconColors.file_foreground;
pub const folder_foreground = SymbolIconColors.folder_foreground;
pub const function_foreground = SymbolIconColors.function_foreground;
pub const interface_foreground = SymbolIconColors.interface_foreground;
pub const key_foreground = SymbolIconColors.key_foreground;
pub const keyword_foreground = SymbolIconColors.keyword_foreground;
pub const method_foreground = SymbolIconColors.method_foreground;
pub const module_foreground = SymbolIconColors.module_foreground;
pub const namespace_foreground = SymbolIconColors.namespace_foreground;
pub const null_foreground = SymbolIconColors.null_foreground;
pub const number_foreground = SymbolIconColors.number_foreground;
pub const object_foreground = SymbolIconColors.object_foreground;
pub const operator_foreground = SymbolIconColors.operator_foreground;
pub const package_foreground = SymbolIconColors.package_foreground;
pub const property_foreground = SymbolIconColors.property_foreground;
pub const reference_foreground = SymbolIconColors.reference_foreground;
pub const snippet_foreground = SymbolIconColors.snippet_foreground;
pub const string_foreground = SymbolIconColors.string_foreground;
pub const struct_foreground = SymbolIconColors.struct_foreground;
pub const text_foreground = SymbolIconColors.text_foreground;
pub const type_parameter_foreground = SymbolIconColors.type_parameter_foreground;
pub const unit_foreground = SymbolIconColors.unit_foreground;
pub const variable_foreground = SymbolIconColors.variable_foreground;
pub const foregroundForIcon = SymbolIconColors.foregroundForIcon;

const foreground: colors.ColorValue = .{ .string = "foreground" };

fn description(comptime name: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "The foreground color for {s} symbols. These symbols appear in the outline, breadcrumb, and suggest widget.",
        .{name},
    );
}

fn registerAlias(registry: *colors.ColorRegistry, id: []const u8, comptime name: []const u8) !void {
    _ = try registry.registerColor(id, null, foreground, description(name), false);
}

fn registerThemed(
    registry: *colors.ColorRegistry,
    id: []const u8,
    comptime name: []const u8,
    dark: []const u8,
    light: []const u8,
) !void {
    _ = try registry.registerColor(id, .{
        .dark = .{ .string = dark },
        .light = .{ .string = light },
        .hc_dark = .{ .string = dark },
        .hc_light = .{ .string = light },
    }, null, description(name), false);
}

/// Registers the symbol icon colors in the workbench color registry.
pub fn register(registry: *colors.ColorRegistry) !void {
    try registerAlias(registry, array_foreground, "array");
    try registerAlias(registry, boolean_foreground, "boolean");
    try registerThemed(registry, class_foreground, "class", "#EE9D28", "#D67E00");
    try registerAlias(registry, color_foreground, "color");
    try registerAlias(registry, constant_foreground, "constant");
    try registerThemed(registry, constructor_foreground, "constructor", "#B180D7", "#652D90");
    try registerThemed(registry, enumerator_foreground, "enumerator", "#EE9D28", "#D67E00");
    try registerThemed(registry, enumerator_member_foreground, "enumerator member", "#75BEFF", "#007ACC");
    try registerThemed(registry, event_foreground, "event", "#EE9D28", "#D67E00");
    try registerThemed(registry, field_foreground, "field", "#75BEFF", "#007ACC");
    try registerAlias(registry, file_foreground, "file");
    try registerAlias(registry, folder_foreground, "folder");
    try registerThemed(registry, function_foreground, "function", "#B180D7", "#652D90");
    try registerThemed(registry, interface_foreground, "interface", "#75BEFF", "#007ACC");
    try registerAlias(registry, key_foreground, "key");
    try registerAlias(registry, keyword_foreground, "keyword");
    try registerThemed(registry, method_foreground, "method", "#B180D7", "#652D90");
    try registerAlias(registry, module_foreground, "module");
    try registerAlias(registry, namespace_foreground, "namespace");
    try registerAlias(registry, null_foreground, "null");
    try registerAlias(registry, number_foreground, "number");
    try registerAlias(registry, object_foreground, "object");
    try registerAlias(registry, operator_foreground, "operator");
    try registerAlias(registry, package_foreground, "package");
    try registerAlias(registry, property_foreground, "property");
    try registerAlias(registry, reference_foreground, "reference");
    try registerAlias(registry, snippet_foreground, "snippet");
    try registerAlias(registry, string_foreground, "string");
    try registerAlias(registry, struct_foreground, "struct");
    try registerAlias(registry, text_foreground, "text");
    try registerAlias(registry, type_parameter_foreground, "type parameter");
    try registerAlias(registry, unit_foreground, "unit");
    try registerThemed(registry, variable_foreground, "variable", "#75BEFF", "#007ACC");
}

test "symbolIcons: map codicons to their foreground colors" {
    try std.testing.expectEqualStrings(class_foreground, foregroundForIcon(codicons.Codicon.symbolClass).?);
    try std.testing.expectEqualStrings(enumerator_foreground, foregroundForIcon(codicons.Codicon.symbolEnum).?);
    try std.testing.expectEqualStrings(enumerator_foreground, foregroundForIcon(codicons.Codicon.symbolValue).?);
    try std.testing.expectEqualStrings(variable_foreground, foregroundForIcon(codicons.Codicon.symbolVariable).?);
    try std.testing.expectEqualStrings(type_parameter_foreground, foregroundForIcon(codicons.Codicon.symbolTypeParameter).?);
    try std.testing.expect(foregroundForIcon(codicons.Codicon.account) == null);
    try std.testing.expect(foregroundForIcon(.{ .id = "symbol-class", .color = .{ .id = "errorForeground" } }) == null);
}
