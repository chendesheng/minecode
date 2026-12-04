// Port of the test fixture
// `extensions/markdown-language-features/src/client/inMemoryDocument.ts`.
//
// `InMemoryDocument` is an `ITextDocument` over a borrowed string; the URI is
// supplied by the caller (the upstream constructor creates it) so the pure
// port has a single owning arena.

const text_document = @import("../types/textDocument.zig");

pub const InMemoryDocument = text_document.ITextDocument;
