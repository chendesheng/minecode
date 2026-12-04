//! Language-service bundles attached to terminal code editors.
//!
//! The diff editor and its sub-editors forward this bundle to the editor
//! contribution wiring without naming the contribution types themselves
//! (`NativeInputServices.attach_language` receives it as an opaque pointer).
//! Defining it here keeps `editor/browser` free of `editor/contrib` imports
//! while the workbench and terminal composition roots construct it.
const languages = @import("../common/languages.zig");
const LanguageFeaturesService = @import("../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const opener_mod = @import("../../platform/opener/common/opener.zig");
const clipboard_mod = @import("../../platform/clipboard/common/clipboardService.zig");
const window_dispatch = @import("../../base/common/windowDispatch.zig");
const inlay = @import("inlayHints/browser/inlayHintsController.zig");
const semantic_tokens = @import("semanticTokens/browser/viewportSemanticTokens.zig");
const rename = @import("rename/browser/rename.zig");
const code_action = @import("codeAction/browser/codeActionController.zig");
const code_lens_cache = @import("codelens/browser/codeLensCache.zig");
const code_lens_widget = @import("codelens/browser/codelensWidget.zig");
const marker_hover = @import("hover/browser/markerHoverParticipant.zig");
const goto_error = @import("gotoError/browser/gotoError.zig");

pub const LanguageServices = struct {
    features: *LanguageFeaturesService,
    cache: ?*code_lens_cache.CodeLensCache = null,
    commands: ?code_lens_widget.CommandHost = null,
    inlay_hints: ?inlay.Services = null,
    semantic_tokens: ?semantic_tokens.Services = null,
    rename: ?rename.Services = null,
    code_actions: ?code_action.Services = null,
    opener: ?opener_mod.IOpenerService = null,
    hover_menus: ?marker_hover.MenuServices = null,
    clipboard: ?clipboard_mod.IClipboardService = null,
    keybinding_label: ?*const fn (context: ?*anyopaque, command_id: []const u8) ?[]const u8 = null,
    keybinding_context: ?*anyopaque = null,
    marker_navigation: ?goto_error.Services = null,
    window: *window_dispatch.Queue,
};
