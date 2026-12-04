// Native port of the folding range result used by
// `vscode-markdown-languageservice/src/languageFeatures/folding.ts`.
//
// Ranges keep the upstream LSP zero-based, inclusive end-line convention; the
// workbench provider adds one to both lines at the editor boundary.

pub const FoldingRangeKind = enum {
    comment,
    imports,
    region,
};

pub const FoldingRange = struct {
    start_line: usize,
    end_line: usize,
    kind: ?FoldingRangeKind = null,
};
