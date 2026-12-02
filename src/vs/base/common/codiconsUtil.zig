// Port of `src/vs/base/common/codiconsUtil.ts`.
//
// Terminal adaptation: upstream fills a module-level `_codiconFontCharacters`
// map while the catalog module is evaluated and looks referenced characters up
// at registration time. Zig has no module evaluation, so the same data is
// materialized as immutable generated tables in `codiconsLibrary.zig` (library
// entries) and `codicons.zig` (derived entries plus the combined lookup). The
// `register` constructor stays the single entry point used by both generated
// catalogs.

const themables = @import("themables.zig");

pub const ThemeIcon = themables.ThemeIcon;

/// A codicon ID, its BMP scalar value and its UTF-8 cell text.
pub const FontCharacter = struct {
    id: []const u8,
    character: u21,
    /// UTF-8 encoding of `character`, used directly by the terminal renderer.
    text: []const u8,
};

/// Upstream `register`: stores `fontCharacter` under `id` and returns the icon
/// value. The catalog tables own the character; this constructor only needs
/// the ID.
pub fn register(id: []const u8, font_character: u21) ThemeIcon {
    _ = font_character;
    return .{ .id = id };
}
