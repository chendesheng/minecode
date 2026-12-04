//! Shared snippet-mode state published by the snippet contribution.
//!
//! Upstream defines `SnippetState` in
//! `editor/contrib/snippet/browser/snippetController2.ts`. The terminal code
//! editor publishes it in its public event/field API and the workbench context
//! keys consume it, so the data contract lives in `editor/common`; the snippet
//! contribution re-exports it.
pub const SnippetState = struct {
    in_snippet_mode: bool = false,
    has_next_tabstop: bool = false,
    has_prev_tabstop: bool = false,
    in_snippet_choice: bool = false,
};
