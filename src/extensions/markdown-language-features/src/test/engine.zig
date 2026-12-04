// Port of the test helper
// `extensions/markdown-language-features/src/test/engine.ts`.
//
// Upstream builds the real `MarkdownItEngine` and optionally installs the
// KaTeX plugin for the fenced-math test. The native engine lives in
// `markdownEngine.zig`; this helper keeps the upstream test import and
// `createNewMarkdownEngine` entry point.
const markdown_engine = @import("../markdownEngine.zig");

pub const MarkdownEngine = markdown_engine.MarkdownEngine;
pub const createNewMarkdownEngine = markdown_engine.createNewMarkdownEngine;
