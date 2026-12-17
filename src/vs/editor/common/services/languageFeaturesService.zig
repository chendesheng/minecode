// Port of the concrete registry collection from
// `src/vs/editor/common/services/languageFeaturesService.ts`.
//
// The registries consumed by `MainThreadLanguageFeatures` and the
// TUI editor contributions are ported; see `languageFeatures.zig` for the
// deferred set.

const std = @import("std");
const Allocator = std.mem.Allocator;
const registry = @import("../languageFeatureRegistry.zig");
const languages = @import("../languages.zig");
const completion = @import("../languages/completion.zig");
const features = @import("languageFeatures.zig");
const inline_completions = @import("../languages/inlineCompletions.zig");

const Accessor = @import("../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const extensions = @import("../../../platform/instantiation/common/extensions.zig");

pub fn registerSingleton(singletons: *extensions.SingletonRegistry) !void {
    try extensions.registerSingleton(singletons, features.language_features_service_id, .{
        .create = createService,
        .dispose = disposeService,
        .supports_delayed_instantiation = true,
    });
}

// The API borrows registry pointers. Only the desktop provider composition
// needs the concrete registry collection for the native editor adapters.
const Instance = struct {
    registries: LanguageFeaturesService,
    api: features.ILanguageFeaturesService,
};

fn createService(allocator: Allocator, _: Accessor) !*features.ILanguageFeaturesService {
    const owner = try allocator.create(Instance);
    owner.registries = .init(allocator);
    owner.api = owner.registries.interface();
    return &owner.api;
}

fn disposeService(allocator: Allocator, api: *features.ILanguageFeaturesService) void {
    const owner: *Instance = @fieldParentPtr("api", api);
    owner.registries.deinit();
    allocator.destroy(owner);
}

pub fn getService(accessor: Accessor) !*LanguageFeaturesService {
    const api = try accessor.get(features.language_features_service_id);
    return @ptrCast(@alignCast(api.context orelse return error.LanguageFeaturesUnavailable));
}

pub const LanguageFeaturesService = struct {
    allocator: Allocator,
    inlay_hints_provider: registry.LanguageFeatureRegistry(languages.InlayHintsProvider),
    document_semantic_tokens_provider: registry.LanguageFeatureRegistry(languages.DocumentSemanticTokensProvider),
    document_range_semantic_tokens_provider: registry.LanguageFeatureRegistry(languages.DocumentRangeSemanticTokensProvider),
    rename_provider: registry.LanguageFeatureRegistry(languages.RenameProvider),
    signature_help_provider: registry.LanguageFeatureRegistry(languages.SignatureHelpProvider),
    folding_range_provider: registry.LanguageFeatureRegistry(languages.FoldingRangeProvider),
    selection_range_provider: registry.LanguageFeatureRegistry(languages.SelectionRangeProvider),
    hover_provider: registry.LanguageFeatureRegistry(languages.HoverProvider),
    completion_provider: registry.LanguageFeatureRegistry(completion.CompletionItemProvider),
    definition_provider: registry.LanguageFeatureRegistry(languages.DefinitionProvider),
    declaration_provider: registry.LanguageFeatureRegistry(languages.DeclarationProvider),
    implementation_provider: registry.LanguageFeatureRegistry(languages.ImplementationProvider),
    type_definition_provider: registry.LanguageFeatureRegistry(languages.TypeDefinitionProvider),
    reference_provider: registry.LanguageFeatureRegistry(languages.ReferenceProvider),
    document_symbol_provider: registry.LanguageFeatureRegistry(languages.DocumentSymbolProvider),
    document_paste_edit_provider: registry.LanguageFeatureRegistry(languages.DocumentPasteEditProvider),
    document_drop_edit_provider: registry.LanguageFeatureRegistry(languages.DocumentDropEditProvider),
    linked_editing_range_provider: registry.LanguageFeatureRegistry(languages.LinkedEditingRangeProvider),
    color_provider: registry.LanguageFeatureRegistry(languages.DocumentColorProvider),
    link_provider: registry.LanguageFeatureRegistry(languages.LinkProvider),
    document_highlight_provider: registry.LanguageFeatureRegistry(languages.DocumentHighlightProvider),
    multi_document_highlight_provider: registry.LanguageFeatureRegistry(languages.MultiDocumentHighlightProvider),
    code_lens_provider: registry.LanguageFeatureRegistry(languages.CodeLensProvider),
    code_action_provider: registry.LanguageFeatureRegistry(languages.CodeActionProvider),
    document_formatting_edit_provider: registry.LanguageFeatureRegistry(languages.DocumentFormattingEditProvider),
    document_range_formatting_edit_provider: registry.LanguageFeatureRegistry(languages.DocumentRangeFormattingEditProvider),
    on_type_formatting_edit_provider: registry.LanguageFeatureRegistry(languages.OnTypeFormattingEditProvider),
    inline_completions_provider: registry.LanguageFeatureRegistry(inline_completions.Provider),

    pub fn init(allocator: Allocator) LanguageFeaturesService {
        return .{
            .allocator = allocator,
            .inlay_hints_provider = .init(allocator),
            .document_semantic_tokens_provider = .init(allocator),
            .document_range_semantic_tokens_provider = .init(allocator),
            .rename_provider = .init(allocator),
            .signature_help_provider = .init(allocator),
            .folding_range_provider = .init(allocator),
            .selection_range_provider = .init(allocator),
            .hover_provider = registry.LanguageFeatureRegistry(languages.HoverProvider).init(allocator),
            .completion_provider = registry.LanguageFeatureRegistry(completion.CompletionItemProvider).init(allocator),
            .definition_provider = registry.LanguageFeatureRegistry(languages.DefinitionProvider).init(allocator),
            .declaration_provider = registry.LanguageFeatureRegistry(languages.DeclarationProvider).init(allocator),
            .implementation_provider = registry.LanguageFeatureRegistry(languages.ImplementationProvider).init(allocator),
            .type_definition_provider = registry.LanguageFeatureRegistry(languages.TypeDefinitionProvider).init(allocator),
            .reference_provider = registry.LanguageFeatureRegistry(languages.ReferenceProvider).init(allocator),
            .document_symbol_provider = registry.LanguageFeatureRegistry(languages.DocumentSymbolProvider).init(allocator),
            .document_paste_edit_provider = registry.LanguageFeatureRegistry(languages.DocumentPasteEditProvider).init(allocator),
            .document_drop_edit_provider = registry.LanguageFeatureRegistry(languages.DocumentDropEditProvider).init(allocator),
            .linked_editing_range_provider = registry.LanguageFeatureRegistry(languages.LinkedEditingRangeProvider).init(allocator),
            .color_provider = registry.LanguageFeatureRegistry(languages.DocumentColorProvider).init(allocator),
            .link_provider = registry.LanguageFeatureRegistry(languages.LinkProvider).init(allocator),
            .document_highlight_provider = registry.LanguageFeatureRegistry(languages.DocumentHighlightProvider).init(allocator),
            .multi_document_highlight_provider = registry.LanguageFeatureRegistry(languages.MultiDocumentHighlightProvider).init(allocator),
            .code_lens_provider = registry.LanguageFeatureRegistry(languages.CodeLensProvider).init(allocator),
            .code_action_provider = registry.LanguageFeatureRegistry(languages.CodeActionProvider).init(allocator),
            .document_formatting_edit_provider = registry.LanguageFeatureRegistry(languages.DocumentFormattingEditProvider).init(allocator),
            .document_range_formatting_edit_provider = registry.LanguageFeatureRegistry(languages.DocumentRangeFormattingEditProvider).init(allocator),
            .on_type_formatting_edit_provider = registry.LanguageFeatureRegistry(languages.OnTypeFormattingEditProvider).init(allocator),
            .inline_completions_provider = .init(allocator),
        };
    }

    pub fn deinit(self: *LanguageFeaturesService) void {
        self.inlay_hints_provider.deinit();
        self.document_semantic_tokens_provider.deinit();
        self.document_range_semantic_tokens_provider.deinit();
        self.rename_provider.deinit();
        self.signature_help_provider.deinit();
        self.folding_range_provider.deinit();
        self.selection_range_provider.deinit();
        self.hover_provider.deinit();
        self.completion_provider.deinit();
        self.definition_provider.deinit();
        self.declaration_provider.deinit();
        self.implementation_provider.deinit();
        self.type_definition_provider.deinit();
        self.reference_provider.deinit();
        self.document_symbol_provider.deinit();
        self.document_paste_edit_provider.deinit();
        self.document_drop_edit_provider.deinit();
        self.linked_editing_range_provider.deinit();
        self.color_provider.deinit();
        self.link_provider.deinit();
        self.document_highlight_provider.deinit();
        self.multi_document_highlight_provider.deinit();
        self.code_lens_provider.deinit();
        self.code_action_provider.deinit();
        self.document_formatting_edit_provider.deinit();
        self.document_range_formatting_edit_provider.deinit();
        self.on_type_formatting_edit_provider.deinit();
        self.inline_completions_provider.deinit();
    }

    pub fn interface(self: *LanguageFeaturesService) features.ILanguageFeaturesService {
        return .{
            .context = self,
            .inlay_hints_provider = &self.inlay_hints_provider,
            .document_semantic_tokens_provider = &self.document_semantic_tokens_provider,
            .document_range_semantic_tokens_provider = &self.document_range_semantic_tokens_provider,
            .rename_provider = &self.rename_provider,
            .signature_help_provider = &self.signature_help_provider,
            .folding_range_provider = &self.folding_range_provider,
            .selection_range_provider = &self.selection_range_provider,
            .hover_provider = &self.hover_provider,
            .completion_provider = &self.completion_provider,
            .definition_provider = &self.definition_provider,
            .declaration_provider = &self.declaration_provider,
            .implementation_provider = &self.implementation_provider,
            .type_definition_provider = &self.type_definition_provider,
            .reference_provider = &self.reference_provider,
            .document_symbol_provider = &self.document_symbol_provider,
            .document_paste_edit_provider = &self.document_paste_edit_provider,
            .document_drop_edit_provider = &self.document_drop_edit_provider,
            .linked_editing_range_provider = &self.linked_editing_range_provider,
            .color_provider = &self.color_provider,
            .link_provider = &self.link_provider,
            .document_highlight_provider = &self.document_highlight_provider,
            .multi_document_highlight_provider = &self.multi_document_highlight_provider,
            .code_lens_provider = &self.code_lens_provider,
            .code_action_provider = &self.code_action_provider,
            .document_formatting_edit_provider = &self.document_formatting_edit_provider,
            .document_range_formatting_edit_provider = &self.document_range_formatting_edit_provider,
            .on_type_formatting_edit_provider = &self.on_type_formatting_edit_provider,
            .inline_completions_provider = &self.inline_completions_provider,
        };
    }
};
