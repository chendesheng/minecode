// Port of the IColorScheme and local IPath contracts from
// src/vs/platform/window/common/window.ts. The terminal launch arena
// provides local file paths in place of URI components sent through IPC.
// Window chrome and menu settings are outside this subset.

pub const IPath = struct {
    path: []const u8,
    selection: ?@import("../../editor/common/editor.zig").ITextEditorSelection = null,
    // Minecode's external editor mode forces text even for image resources.
    force_text: bool = false,
};

pub const IColorScheme = struct {
    dark: bool,
    highContrast: bool,
};
