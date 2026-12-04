// Port of the command metadata and configuration types from
// `src/vs/editor/contrib/dropOrPasteInto/browser/copyPasteContribution.ts`.
//
// The editor action/command registration itself is TUI wiring: this portable
// file exports the upstream ids and preference value consumed by the
// controller. `DefaultPasteProvidersFeature` is not registered here.

pub const pasteAsCommandId = "editor.action.pasteAs";

/// Upstream `PreferredPasteConfiguration` is a hierarchical kind string.
pub const PreferredPasteConfiguration = []const u8;
