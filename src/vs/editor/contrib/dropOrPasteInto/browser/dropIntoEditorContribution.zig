// Port of the command metadata and configuration types from
// `src/vs/editor/contrib/dropOrPasteInto/browser/dropIntoEditorContribution.ts`.
//
// The editor command registration itself is TUI wiring: this portable file
// exports the upstream ids and preference value consumed by the controller.
// `DefaultDropProvidersFeature` is not registered here.

/// Upstream `PreferredDropConfiguration` is a hierarchical kind string.
pub const PreferredDropConfiguration = []const u8;
