// Native Markdown extension tests. These exercise the ported registration,
// URI/MIME helpers, paste-URL adapter, and copy-file/drop providers under
// `src/extensions/markdown-language-features/`. They are a TUI-layer test
// because the extension modules are instantiated with the terminal workbench.
comptime {
    _ = @import("./extensions/markdown-language-features/src/test/openDocumentLink.test.zig");
    _ = @import("./extensions/markdown-language-features/src/test/pasteUrl.test.zig");
    _ = @import("./extensions/markdown-language-features/src/test/copyFile.test.zig");
    _ = @import("./extensions/markdown-language-features/src/languageFeatures/copyFiles/copyFiles.zig");
    _ = @import("./extensions/markdown-language-features/src/languageFeatures/copyFiles/dropOrPasteResource.zig");
    _ = @import("./extensions/markdown-language-features/src/languageFeatures/copyFiles/newFilePathGenerator.zig");
    _ = @import("./extensions/markdown-language-features/src/languageFeatures/copyFiles/shared.zig");
    _ = @import("./extensions/markdown-language-features/src/languageFeatures/copyFiles/smartDropOrPaste.zig");
    _ = @import("./extensions/markdown-language-features/src/languageFeatures/copyFiles/snippets.zig");
    _ = @import("./extensions/markdown-language-features/src/languageFeatures/pasteDropProviders.zig");
    _ = @import("./extensions/markdown-language-features/src/types/textDocument.zig");
    _ = @import("./extensions/markdown-language-features/src/util/mimes.zig");
    _ = @import("./extensions/markdown-language-features/src/util/openDocumentLink.zig");
    _ = @import("./extensions/markdown-language-features/src/util/schemes.zig");
    _ = @import("./extensions/markdown-language-features/src/util/uri.zig");
    _ = @import("./extensions/markdown-language-features/src/util/uriList.zig");
}
