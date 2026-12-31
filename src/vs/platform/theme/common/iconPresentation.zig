// Terminal icon presentation values.
//
// VS Code carries a `ThemeIcon` through every contribution and lets the
// browser's codicon stylesheet paint it. The terminal has no stylesheet: the
// renderer must choose a glyph or the control's plain fallback *before* it
// measures the label. This module holds that portable value. The concrete
// resolver (product icon theme lookup plus Nerd Font selection) lives in the
// workbench theme service; renderers receive it as an `IIconPresenter` through
// their theme palette, so `src/vs/` never imports `src/tui/`.
//
// A terminal artwork override (`Icon.nerd`) is a per-use choice from the icon
// inventory. It applies when the icon resolves to its built-in default; a
// product icon theme definition always wins, which is what makes a Refactor
// Preview override independent from the editor lightbulb.

const std = @import("std");
const themables = @import("../../../base/common/themables.zig");
const codicons_mod = @import("../../../base/common/codicons.zig");
const codicons = codicons_mod.Codicon;

pub const ThemeIcon = themables.ThemeIcon;

/// Terminal font mode. `nerd` draws the codicon or the inventory's verified
/// Nerd Font glyph; `plain` draws the fallback text so a font without the
/// glyphs does not show missing-glyph boxes.
pub const FontMode = enum {
    nerd,
    plain,
};

/// A terminal icon value: the upstream `ThemeIcon`, the fallback text used in
/// plain mode (or when the definition cannot be drawn) and an optional Nerd
/// Font artwork override for this use.
pub const Icon = struct {
    theme_icon: ThemeIcon,
    fallback: []const u8,
    nerd: ?[]const u8 = null,

    pub fn init(theme_icon: ThemeIcon, fallback: []const u8) Icon {
        return .{ .theme_icon = theme_icon, .fallback = fallback };
    }

    /// Returns a copy with the inventory's Nerd Font artwork for this use.
    pub fn withNerdArtwork(self: Icon, artwork: []const u8) Icon {
        var copy = self;
        copy.nerd = artwork;
        return copy;
    }
};

/// Convenience constructor for a codicon with plain fallback text.
pub fn codicon(value: ThemeIcon, fallback: []const u8) Icon {
    return .init(value, fallback);
}

/// Convenience constructor for a registered icon ID with plain fallback text.
pub fn icon(id: []const u8, fallback: []const u8) Icon {
    return .init(.{ .id = id }, fallback);
}

/// Resolves a VS Code Codicon ID to its canonical UTF-8 codepoint string,
/// independent of terminal Nerd Font settings, so GUI SVG rendering always
/// resolves the upstream Codicon even when plain terminal fallbacks are active.
pub fn codiconTextForId(id: []const u8) ?[]const u8 {
    for (codicons_mod.getCodiconFontCharacters()) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry.text;
    }
    return null;
}

pub fn codiconText(value: Icon) ?[]const u8 {
    return codiconTextForId(value.theme_icon.id);
}

/// Shared right/down disclosure artwork, matching the Explorer's twisties.
/// The explorer, folding gutter, sticky lines and tree rows use one plain
/// fallback and one product-icon lookup rather than inventing local arrows.
pub fn disclosureIcon(expanded: bool) Icon {
    return if (expanded) codicon(codicons.chevronDown, "▾") else codicon(codicons.chevronRight, "▸");
}

pub fn disclosureGlyph(presenter: ?IIconPresenter, expanded: bool) []const u8 {
    const value = disclosureIcon(expanded);
    return if (presenter) |icons| icons.resolveIcon(value) else value.fallback;
}

/// Markdown code blocks and editor hovers share nf-cod-copy (U+EBCC).
pub fn copyGlyph(presenter: ?IIconPresenter, copied: bool) []const u8 {
    const value = if (copied) codicon(codicons.check, "✓") else codicon(codicons.copy, "⧉");
    return if (presenter) |icons| icons.resolveIcon(value) else value.fallback;
}

/// Checkbox artwork has no upstream Codicon; the inventory's Material Design
/// glyphs are terminal artwork choices, with the text form as the fallback.
pub fn checkboxIcon(checked: bool) Icon {
    return .{
        .theme_icon = .{ .id = if (checked) "checkbox-checked" else "checkbox-unchecked" },
        .fallback = if (checked) "☑" else "☐",
        .nerd = if (checked) "\u{f0135}" else "\u{f0131}",
    };
}

/// Resolution interface implemented by the workbench theme service. A null
/// presenter in the palette means "plain": render `Icon.fallback`.
pub const IIconPresenter = struct {
    context: *anyopaque,
    resolve: *const fn (context: *anyopaque, value: Icon) []const u8,

    pub fn resolveIcon(self: IIconPresenter, value: Icon) []const u8 {
        return self.resolve(self.context, value);
    }
};

test "disclosure glyphs share right and down codicons and plain fallbacks" {
    const Presenter = struct {
        fn resolve(_: *anyopaque, value: Icon) []const u8 {
            if (std.mem.eql(u8, value.theme_icon.id, codicons.chevronDown.id)) return "\u{eab4}";
            if (std.mem.eql(u8, value.theme_icon.id, codicons.chevronRight.id)) return "\u{eab6}";
            return "";
        }
    };
    var context: u8 = 0;
    const presenter: IIconPresenter = .{ .context = &context, .resolve = Presenter.resolve };
    try std.testing.expectEqualStrings("▾", disclosureGlyph(null, true));
    try std.testing.expectEqualStrings("▸", disclosureGlyph(null, false));
    try std.testing.expectEqualStrings("\u{eab4}", disclosureGlyph(presenter, true));
    try std.testing.expectEqualStrings("\u{eab6}", disclosureGlyph(presenter, false));
}
