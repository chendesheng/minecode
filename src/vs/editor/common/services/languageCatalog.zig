// Terminal adaptation for the editor/workbench language boundary.
//
// Upstream `ILanguageService` is a workbench service: built-in and contributed
// language extension points are registered by `WorkbenchLanguageService`, and
// `languageConfigurationExtensionPoint.ts` loads each language's
// `language-configuration.json`. The terminal port keeps a `LanguageService`
// per shared editor document (the editor owns model language state), so the
// document needs a narrow contract to apply the workbench-owned catalog
// without importing any workbench module.
//
// The workbench implementation (`WorkbenchLanguageCatalog`) owns language
// discovery, JSONC configuration loading, the bundled fallback data and
// declarative grammar registration. The document owns the resulting
// `ILanguageService` registration and the lifetime of the strings it borrows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const LanguageService = @import("languageService.zig").LanguageService;
const language_configuration = @import("../languages/languageConfiguration.zig");

pub const LanguageCatalog = struct {
    context: *anyopaque,
    on_did_change: ?*@import("../../../base/common/event.zig").Emitter(void) = null,
    /// Native document references can outlive the window during restoration.
    /// Detach their subscriptions before the catalog storage is released.
    on_will_dispose: ?*@import("../../../base/common/event.zig").Emitter(void) = null,
    /// Registers the bundled and contributed language extension points.
    /// Called when a document is created and when a late extension scan
    /// replaces the catalog.
    register_languages: *const fn (context: *anyopaque, language_service: *LanguageService) anyerror!void,
    /// Applies the host-owned work for `language_id`: registers a contributed
    /// grammar/tokenizer when one exists and returns its language
    /// configuration. Configuration strings are owned by `arena`; compiled
    /// regexes are owned by the caller's language service. Null means the
    /// language has no configuration.
    configure_language: *const fn (context: *anyopaque, arena: Allocator, language_id: []const u8) anyerror!?language_configuration.LanguageConfiguration,
};
