// Port of the registry subset of
// `src/vs/editor/common/services/languageFeatures.ts`.
//
// The root instantiation service owns the delayed registries shared by
// editor contributions and language extensions in a window.
//
// Deferred registries from upstream (call/type hierarchy and the
// remaining language-feature registries) are not present.

const registry = @import("../languageFeatureRegistry.zig");
const languages = @import("../languages.zig");
const completion = @import("../languages/completion.zig");
const inline_completions = @import("../languages/inlineCompletions.zig");

pub const ILanguageFeaturesService = struct {
    context: ?*anyopaque = null,
    inlay_hints_provider: *registry.LanguageFeatureRegistry(languages.InlayHintsProvider),
    document_semantic_tokens_provider: *registry.LanguageFeatureRegistry(languages.DocumentSemanticTokensProvider),
    document_range_semantic_tokens_provider: *registry.LanguageFeatureRegistry(languages.DocumentRangeSemanticTokensProvider),
    rename_provider: *registry.LanguageFeatureRegistry(languages.RenameProvider),
    signature_help_provider: *registry.LanguageFeatureRegistry(languages.SignatureHelpProvider),
    folding_range_provider: *registry.LanguageFeatureRegistry(languages.FoldingRangeProvider),
    selection_range_provider: *registry.LanguageFeatureRegistry(languages.SelectionRangeProvider),
    hover_provider: *registry.LanguageFeatureRegistry(languages.HoverProvider),
    completion_provider: *registry.LanguageFeatureRegistry(completion.CompletionItemProvider),
    definition_provider: *registry.LanguageFeatureRegistry(languages.DefinitionProvider),
    declaration_provider: *registry.LanguageFeatureRegistry(languages.DeclarationProvider),
    implementation_provider: *registry.LanguageFeatureRegistry(languages.ImplementationProvider),
    type_definition_provider: *registry.LanguageFeatureRegistry(languages.TypeDefinitionProvider),
    reference_provider: *registry.LanguageFeatureRegistry(languages.ReferenceProvider),
    document_symbol_provider: *registry.LanguageFeatureRegistry(languages.DocumentSymbolProvider),
    document_paste_edit_provider: *registry.LanguageFeatureRegistry(languages.DocumentPasteEditProvider),
    document_drop_edit_provider: *registry.LanguageFeatureRegistry(languages.DocumentDropEditProvider),
    linked_editing_range_provider: *registry.LanguageFeatureRegistry(languages.LinkedEditingRangeProvider),
    color_provider: *registry.LanguageFeatureRegistry(languages.DocumentColorProvider),
    link_provider: *registry.LanguageFeatureRegistry(languages.LinkProvider),
    document_highlight_provider: *registry.LanguageFeatureRegistry(languages.DocumentHighlightProvider),
    multi_document_highlight_provider: *registry.LanguageFeatureRegistry(languages.MultiDocumentHighlightProvider),
    code_lens_provider: *registry.LanguageFeatureRegistry(languages.CodeLensProvider),
    code_action_provider: *registry.LanguageFeatureRegistry(languages.CodeActionProvider),
    document_formatting_edit_provider: *registry.LanguageFeatureRegistry(languages.DocumentFormattingEditProvider),
    document_range_formatting_edit_provider: *registry.LanguageFeatureRegistry(languages.DocumentRangeFormattingEditProvider),
    on_type_formatting_edit_provider: *registry.LanguageFeatureRegistry(languages.OnTypeFormattingEditProvider),
    inline_completions_provider: *registry.LanguageFeatureRegistry(inline_completions.Provider),
};

pub const language_features_service_id = @import("../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(ILanguageFeaturesService, "languageFeaturesService");
