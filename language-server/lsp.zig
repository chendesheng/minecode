//! In-process LSP textDocument requests and notifications. Strings are borrowed
//! for the duration of a call. Positions use the LSP UTF-8 encoding (zero-based
//! lines and byte columns). No JSON-RPC serialization is needed between Zig peers.

const std = @import("std");

pub const Position = struct {
    line: u32,
    character: u32,

    pub fn create(line: u32, character: u32) Position {
        return .{ .line = line, .character = character };
    }

    pub fn fromByteColumn(line: usize, character: usize) ?Position {
        return .{
            .line = std.math.cast(u32, line) orelse return null,
            .character = std.math.cast(u32, character) orelse return null,
        };
    }

    pub fn eql(a: Position, b: Position) bool {
        return a.line == b.line and a.character == b.character;
    }
};

pub const Range = struct {
    start: Position,
    end: Position,

    pub fn create(start: Position, end: Position) Range {
        return .{ .start = start, .end = end };
    }

    pub fn createCoords(start_line: u32, start_char: u32, end_line: u32, end_char: u32) Range {
        return .{
            .start = .{ .line = start_line, .character = start_char },
            .end = .{ .line = end_line, .character = end_char },
        };
    }

    pub fn eql(a: Range, b: Range) bool {
        return a.start.eql(b.start) and a.end.eql(b.end);
    }
};

pub const TextDocumentContentChangeEvent = struct {
    /// Optional 0-based (line, UTF-8 byte column) range. If null and
    /// `range_offset` is null, replaces the entire document.
    range: ?Range = null,
    /// Optional byte offset/length alternative (used directly from editor
    /// `ModelContentChangedEvent.changes`).
    range_offset: ?usize = null,
    range_length: ?usize = null,
    text: []const u8,
};

pub const TextDocumentIdentifier = struct { uri: []const u8 };
pub const VersionedTextDocumentIdentifier = struct { uri: []const u8, version: i64 };
pub const TextDocumentItem = struct {
    uri: []const u8,
    language_id: []const u8,
    version: i64,
    text: []const u8,
};
pub const DidOpenTextDocumentParams = struct { text_document: TextDocumentItem };
pub const DidChangeTextDocumentParams = struct {
    text_document: VersionedTextDocumentIdentifier,
    content_changes: []const TextDocumentContentChangeEvent,
};
pub const DidCloseTextDocumentParams = struct { text_document: TextDocumentIdentifier };

/// Native requests can pin the version for work queued on a background worker.
pub const DocumentParams = struct {
    text_document: TextDocumentIdentifier,
    version: ?i64 = null,
};
pub const TextDocumentPositionParams = struct {
    text_document: TextDocumentIdentifier,
    version: ?i64 = null,
    position: Position,
};
