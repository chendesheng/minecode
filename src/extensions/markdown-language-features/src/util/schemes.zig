// Port of `extensions/markdown-language-features/src/util/schemes.ts`.

const std = @import("std");

pub const Schemes = struct {
    pub const http = "http";
    pub const https = "https";
    pub const file = "file";
    pub const untitled = "untitled";
    pub const mailto = "mailto";
    pub const vscode = "vscode";
    pub const vscode_insiders = "vscode-insiders";
    pub const notebook_cell = "vscode-notebook-cell";
};

pub fn isOfScheme(scheme: []const u8, link: []const u8) bool {
    if (link.len < scheme.len + 1) return false;
    if (!std.ascii.eqlIgnoreCase(link[0..scheme.len], scheme)) return false;
    return link[scheme.len] == ':';
}

const testing = std.testing;

test "schemes: isOfScheme" {
    try testing.expect(isOfScheme(Schemes.file, "file:///a"));
    try testing.expect(isOfScheme(Schemes.file, "FILE:///a"));
    try testing.expect(!isOfScheme(Schemes.file, "filex:///a"));
}
