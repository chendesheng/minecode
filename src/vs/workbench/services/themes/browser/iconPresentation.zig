// Terminal glyph selection for `ThemeIcon` values.
//
// Upstream resolves an icon to a CSS font character and lets the browser pick
// the font. The terminal must choose the actual cell text: the Nerd Font glyph
// of the resolved definition, the inventory's artwork override, or the
// control's plain fallback. Selection follows the product icon theme lookup
// order (direct override, inherited default override, then the built-in
// definition); a definition that needs a font the terminal cannot load falls
// back instead of drawing a private-use codepoint from an unknown font.

const std = @import("std");

const icon_registry = @import("../../../../platform/theme/common/iconRegistry.zig");
const platform_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const product_icon_theme_data = @import("productIconThemeData.zig");

pub const FontMode = platform_presentation.FontMode;
pub const Icon = platform_presentation.Icon;
pub const IIconPresenter = platform_presentation.IIconPresenter;
pub const IconDefinition = icon_registry.IconDefinition;
pub const ProductIconThemeData = product_icon_theme_data.ProductIconThemeData;

pub const IconPresentation = struct {
    registry: *icon_registry.IconRegistry,
    product_theme: ?*const ProductIconThemeData = null,
    font_mode: FontMode = .nerd,

    pub fn interface(self: *const IconPresentation) IIconPresenter {
        return .{
            .context = @constCast(self),
            .resolve = struct {
                fn run(context: *anyopaque, value: Icon) []const u8 {
                    const presentation: *const IconPresentation = @ptrCast(@alignCast(context));
                    return presentation.resolve(value);
                }
            }.run,
        };
    }

    /// Resolves `value` to cell text. Plain mode always uses the fallback.
    /// Nerd mode prefers a product icon theme definition (direct or inherited),
    /// then this use's artwork override, then the built-in codicon character.
    pub fn resolve(self: *const IconPresentation, value: Icon) []const u8 {
        if (self.font_mode == .plain) return value.fallback;

        const contribution = self.registry.getIcon(value.theme_icon.id) orelse
            return value.nerd orelse value.fallback;

        const registry_interface = self.registry.interface();
        if (self.product_theme) |theme| {
            if (theme.getIcon(contribution, &registry_interface)) |resolved| {
                if (resolved.from_theme) {
                    // A product icon theme definition always wins; an artwork
                    // override only describes the built-in presentation.
                    return drawableText(resolved.definition) orelse value.fallback;
                }
                if (value.nerd) |artwork| return artwork;
                return drawableText(resolved.definition) orelse value.fallback;
            }
            return value.nerd orelse value.fallback;
        }

        const definition = contribution.getDefinition(&registry_interface) orelse
            return value.nerd orelse value.fallback;
        if (value.nerd) |artwork| return artwork;
        return drawableText(definition) orelse value.fallback;
    }
};

/// A definition can be drawn directly when it uses the default codicon font
/// (Nerd Fonts include the Codicon range) and carries text. Custom icon fonts
/// are not loaded by the terminal, so their private-use characters would be
/// missing glyphs.
fn drawableText(definition: IconDefinition) ?[]const u8 {
    if (definition.font != null) return null;
    if (definition.font_character.len == 0) return null;
    return definition.font_character;
}
