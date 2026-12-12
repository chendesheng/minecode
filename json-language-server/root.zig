pub const lsp = @import("lsp");
pub const jsonc = @import("jsonc-parser/src/main.zig");
pub const server = @import("server/jsonService.zig");
pub const service = @import("vscode-json-languageservice/src/jsonLanguageService.zig");
pub const uri = @import("vscode-json-languageservice/src/uri.zig");

pub const Server = server.JsonService;
pub const TextDocumentService = server.TextDocumentService;

test {
    _ = @import("tests.zig");
}
