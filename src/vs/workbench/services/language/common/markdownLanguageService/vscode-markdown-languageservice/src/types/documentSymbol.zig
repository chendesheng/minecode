// Native port of the document symbol result used by
// `vscode-markdown-languageservice/src/languageFeatures/documentSymbols.ts`.
//
// `vscode-languageserver-types` is replaced by owned native values. The
// service returns zero-based UTF-8 ranges and the workbench converts them to
// the editor's one-based model ranges at the provider boundary.

const std = @import("std");
const Allocator = std.mem.Allocator;
const range_mod = @import("range.zig");
const Range = range_mod.Range;

/// LSP `SymbolKind` values retained for the native symbol surface.
pub const SymbolKind = enum(u32) {
    file = 1,
    module = 2,
    namespace = 3,
    package = 4,
    class = 5,
    method = 6,
    property = 7,
    field = 8,
    constructor = 9,
    enum_ = 10,
    interface = 11,
    function = 12,
    variable = 13,
    constant = 14,
    string = 15,
    number = 16,
    boolean = 17,
    array = 18,
    object = 19,
    key = 20,
    null_ = 21,
    enum_member = 22,
    struct_ = 23,
    event = 24,
    operator = 25,
    type_parameter = 26,
};

pub const DocumentSymbol = struct {
    name: []u8,
    detail: []u8 = &.{},
    kind: SymbolKind = .string,
    range: Range,
    selection_range: Range,
    children: []DocumentSymbol = &.{},

    pub fn deinit(self: *DocumentSymbol, allocator: Allocator) void {
        allocator.free(self.name);
        if (self.detail.len > 0) allocator.free(self.detail);
        for (self.children) |*child| child.deinit(allocator);
        allocator.free(self.children);
        self.* = undefined;
    }
};

pub fn deinitSymbols(allocator: Allocator, symbols: []DocumentSymbol) void {
    for (symbols) |*symbol| symbol.deinit(allocator);
    allocator.free(symbols);
}
