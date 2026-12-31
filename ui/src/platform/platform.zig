//! Comptime GUI platform selection and interface contract validation.
//!
//! Each OS backend (`platform/macos/`, future `platform/linux/` and
//! `platform/windows/`, plus `platform/headless/` for CI tests) must satisfy
//! `validatePlatform(P)` at comptime.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const types = @import("types.zig");
pub const Headless = @import("headless/backend.zig");
pub const GuiHost = @import("gui_host.zig").GuiHost;
pub const utf8_utf16 = @import("macos/utf8_utf16.zig");

pub const native_gui_enabled: bool = build_options.gui and builtin.os.tag == .macos;

/// Comptime-selected native GUI platform for the current target.
pub const Native = if (native_gui_enabled)
    @import("macos/backend.zig")
else
    Headless;

/// Verifies at comptime that `P` implements the required GUI platform surface
/// (`App`, `Window`, `Renderer`, `Text`, `ImageSink`).
pub fn validatePlatform(comptime P: type) void {
    comptime {
        if (!@hasDecl(P, "App")) @compileError("Platform must declare `App`");
        if (!@hasDecl(P, "Window")) @compileError("Platform must declare `Window`");
        if (!@hasDecl(P, "Renderer")) @compileError("Platform must declare `Renderer`");
        if (!@hasDecl(P, "Text")) @compileError("Platform must declare `Text`");
        if (!@hasDecl(P, "ImageSink")) @compileError("Platform must declare `ImageSink`");

        for (.{ "init", "deinit", "run", "stop", "wake", "clipboardRead", "clipboardWrite" }) |m| {
            if (!@hasDecl(P.App, m)) @compileError("Platform.App missing `" ++ m ++ "`");
        }
        for (.{ "create", "destroy", "setTitle", "metrics", "requestRedraw", "setCursor", "setImeEnabled", "setImeCursorRect", "cancelImeComposition" }) |m| {
            if (!@hasDecl(P.Window, m)) @compileError("Platform.Window missing `" ++ m ++ "`");
        }
        for (.{ "init", "deinit", "resize", "uploadAtlasRegion", "uploadImage", "releaseImage", "submitFrame" }) |m| {
            if (!@hasDecl(P.Renderer, m)) @compileError("Platform.Renderer missing `" ++ m ++ "`");
        }
        for (.{ "init", "deinit", "textEngine", "rasterizeGlyph" }) |m| {
            if (!@hasDecl(P.Text, m)) @compileError("Platform.Text missing `" ++ m ++ "`");
        }
        if (!@hasDecl(P.ImageSink, "imageSink")) @compileError("Platform.ImageSink missing `imageSink`");
    }
}

comptime {
    validatePlatform(Headless);
    validatePlatform(Native);
}
