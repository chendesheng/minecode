pub const lsp = @import("lsp");
pub const codeActionTypes = @import("vscode-markdown-languageservice/src/languageFeatures/codeActions/codeActionTypes.zig");
pub const config = @import("vscode-markdown-languageservice/src/config.zig");
pub const diagnostics = @import("vscode-markdown-languageservice/src/languageFeatures/diagnostics.zig");
pub const documentSymbol = @import("vscode-markdown-languageservice/src/types/documentSymbol.zig");
pub const editBuilder = @import("vscode-markdown-languageservice/src/util/editBuilder.zig");
pub const fileRename = @import("vscode-markdown-languageservice/src/languageFeatures/fileRename.zig");
pub const foldingRange = @import("vscode-markdown-languageservice/src/types/foldingRange.zig");
pub const path = @import("vscode-markdown-languageservice/src/util/path.zig");
pub const pathCompletions = @import("vscode-markdown-languageservice/src/languageFeatures/pathCompletions.zig");
pub const position = @import("vscode-markdown-languageservice/src/types/position.zig");
pub const range = @import("vscode-markdown-languageservice/src/types/range.zig");
pub const rename = @import("vscode-markdown-languageservice/src/languageFeatures/rename.zig");
pub const server = @import("server/markdownLanguageServer.zig");
pub const smartSelect = @import("vscode-markdown-languageservice/src/languageFeatures/smartSelect.zig");
pub const textDocument = @import("vscode-markdown-languageservice/src/types/textDocument.zig");
pub const updatePastedLinks = @import("vscode-markdown-languageservice/src/languageFeatures/updatePastedLinks.zig");
pub const uri = @import("vscode-markdown-languageservice/src/util/uri.zig");
pub const workspace = @import("vscode-markdown-languageservice/src/workspace.zig");
pub const workspaceSymbols = @import("vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.zig");

pub const Server = server.Server;
pub const TextDocumentService = server.TextDocumentService;

test {
    _ = @import("tests.zig");
}
