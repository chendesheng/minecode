// Port of the product-icon-theme resolution in
// `src/vs/workbench/services/themes/browser/productIconThemeData.ts`.
//
// Terminal adaptation: a product icon theme document is supplied by the host
// through `setIconDefinition` rather than parsed from an extension manifest;
// the terminal cannot load custom icon fonts. `font_character` stores the
// decoded UTF-8 cell text (the browser keeps the CSS escape), because the
// renderer emits text instead of resolving a font character through CSS.

const std = @import("std");
const Allocator = std.mem.Allocator;

const icon_registry = @import("../../../../platform/theme/common/iconRegistry.zig");

pub const IconDefinition = icon_registry.IconDefinition;
pub const IIconRegistry = icon_registry.IIconRegistry;

/// A definition plus where it came from: a selected product icon theme
/// override (directly or through an inherited default) or the contribution's
/// built-in default.
pub const ResolvedIconDefinition = struct {
    definition: IconDefinition,
    from_theme: bool,
};

/// Upstream `DEFAULT_PRODUCT_ICON_THEME_ID`; the picker's Default entry uses
/// this id and the setting stores `ThemeSettingDefaults.PRODUCT_ICON_THEME`.
pub const DEFAULT_PRODUCT_ICON_THEME_ID = "";

pub const ProductIconThemeData = struct {
    allocator: Allocator,
    id: []const u8,
    label: []const u8,
    /// Theme overrides by icon contribution ID. Keys and the stored
    /// `font_character` text are owned by this data.
    icon_definitions: std.StringHashMap(IconDefinition),

    pub fn init(allocator: Allocator) ProductIconThemeData {
        return .{
            .allocator = allocator,
            .id = DEFAULT_PRODUCT_ICON_THEME_ID,
            .label = "Default",
            .icon_definitions = std.StringHashMap(IconDefinition).init(allocator),
        };
    }

    pub fn deinit(self: *ProductIconThemeData) void {
        var iterator = self.icon_definitions.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.font_character);
        }
        self.icon_definitions.deinit();
    }

    /// Registers or replaces a theme definition for `id`. The upstream
    /// document supplies CSS-escaped characters (`\ea61`); they are decoded to
    /// UTF-8 text here. An invalid character is rejected rather than stored.
    pub fn setIconDefinition(self: *ProductIconThemeData, id: []const u8, definition: IconDefinition) !void {
        const text = try decodeFontCharacter(self.allocator, definition.font_character);
        errdefer self.allocator.free(text);
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);

        if (self.icon_definitions.fetchRemove(id)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.font_character);
        }

        var owned = definition;
        owned.font_character = text;
        try self.icon_definitions.put(id_copy, owned);
    }

    /// Upstream `_resolveIconDefinition`: check the theme for the requested ID,
    /// then for each registered default ID in turn, then fall back to the
    /// contribution's final concrete definition. A missing referenced ID
    /// yields no definition.
    pub fn getIcon(
        self: *const ProductIconThemeData,
        contribution: *const icon_registry.IconContribution,
        registry: *const IIconRegistry,
    ) ?ResolvedIconDefinition {
        if (self.icon_definitions.get(contribution.id)) |definition| {
            return .{ .definition = definition, .from_theme = true };
        }

        var defaults = contribution.defaults;
        while (defaults == .theme_icon) {
            const referenced = registry.get_icon(registry.context, defaults.theme_icon.id) orelse return null;
            if (self.icon_definitions.get(referenced.id)) |definition| {
                return .{ .definition = definition, .from_theme = true };
            }
            defaults = referenced.defaults;
        }
        return .{ .definition = defaults.definition, .from_theme = false };
    }
};

/// Decodes an upstream font character to owned UTF-8 text. A CSS escape
/// (`\ea61`) becomes the encoded codepoint; literal text is copied unchanged.
fn decodeFontCharacter(allocator: Allocator, font_character: []const u8) ![]u8 {
    if (font_character.len == 0) return error.InvalidFontCharacter;
    if (font_character[0] == '\\') {
        const codepoint = icon_registry.parseFontCharacter(font_character) orelse return error.InvalidFontCharacter;
        var buffer: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(codepoint, &buffer) catch return error.InvalidFontCharacter;
        return allocator.dupe(u8, buffer[0..length]);
    }
    return allocator.dupe(u8, font_character);
}
