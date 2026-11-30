// Port of `node-jsonc-parser/src/impl/scanner.ts`.
//
// Deliberate UTF-8 adaptations:
// - All offsets, lengths, and character columns are 0-based UTF-8 byte counts.
// - Valid `\uD800`..`\uDBFF` + `\uDC00`..`\uDFFF` surrogate pairs decode to
//   their UTF-8 scalar value. Unpaired surrogate escapes decode to U+FFFD.
// - Invalid raw UTF-8 bytes in string literals produce `ScanError.InvalidCharacter`
//   and are replaced with U+FFFD instead of panicking; invalid raw UTF-8 bytes
//   inside comments also set `ScanError.InvalidCharacter`.
// - Comment token values use `token_offset` (`pos`) rather than upstream's
//   `pos - 1` so `getTokenValue()` matches `text[token_offset..pos]`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const main = @import("../main.zig");
const ScanError = main.ScanError;
const SyntaxKind = main.SyntaxKind;

const replacement_utf8 = "\xEF\xBF\xBD";

pub const JSONScanner = struct {
    allocator: Allocator,
    text: []const u8,
    ignore_trivia: bool,
    pos: usize = 0,
    value_slice: []const u8 = "",
    value_buf: std.ArrayListUnmanaged(u8) = .empty,
    use_buf: bool = false,
    token_offset: usize = 0,
    token: SyntaxKind = .Unknown,
    line_number: usize = 0,
    line_start_offset: usize = 0,
    token_line_start_offset: usize = 0,
    prev_token_line_start_offset: usize = 0,
    scan_error: ScanError = .None,

    pub fn init(allocator: Allocator, text: []const u8, ignore_trivia: bool) JSONScanner {
        return .{
            .allocator = allocator,
            .text = text,
            .ignore_trivia = ignore_trivia,
        };
    }

    pub fn deinit(self: *JSONScanner) void {
        self.value_buf.deinit(self.allocator);
    }

    pub fn setPosition(self: *JSONScanner, new_position: usize) void {
        self.pos = @min(new_position, self.text.len);
        self.value_slice = "";
        self.value_buf.clearRetainingCapacity();
        self.use_buf = false;
        self.token_offset = 0;
        self.token = .Unknown;
        self.scan_error = .None;
    }

    pub fn getPosition(self: *const JSONScanner) usize {
        return self.pos;
    }

    pub fn getToken(self: *const JSONScanner) SyntaxKind {
        return self.token;
    }

    pub fn getTokenValue(self: *const JSONScanner) []const u8 {
        return if (self.use_buf) self.value_buf.items else self.value_slice;
    }

    pub fn getTokenOffset(self: *const JSONScanner) usize {
        return self.token_offset;
    }

    pub fn getTokenLength(self: *const JSONScanner) usize {
        return self.pos - self.token_offset;
    }

    pub fn getTokenStartLine(self: *const JSONScanner) usize {
        return self.line_start_offset;
    }

    pub fn getTokenStartCharacter(self: *const JSONScanner) usize {
        return self.token_offset - self.prev_token_line_start_offset;
    }

    pub fn getTokenError(self: *const JSONScanner) ScanError {
        return self.scan_error;
    }

    pub fn scan(self: *JSONScanner) SyntaxKind {
        return if (self.ignore_trivia) self.scanNextNonTrivia() else self.scanNext();
    }

    fn scanNextNonTrivia(self: *JSONScanner) SyntaxKind {
        while (true) {
            const result = self.scanNext();
            if (@backingInt(result) < @backingInt(SyntaxKind.LineCommentTrivia) or @backingInt(result) > @backingInt(SyntaxKind.Trivia)) {
                return result;
            }
        }
    }

    fn scanHexDigits(self: *JSONScanner, count: usize, exact: bool) i32 {
        var digits: usize = 0;
        var val: i32 = 0;
        while (digits < count or !exact) {
            if (self.pos >= self.text.len) break;
            const ch = self.text[self.pos];
            if (ch >= '0' and ch <= '9') {
                val = val * 16 + @as(i32, ch - '0');
            } else if (ch >= 'A' and ch <= 'F') {
                val = val * 16 + @as(i32, ch - 'A') + 10;
            } else if (ch >= 'a' and ch <= 'f') {
                val = val * 16 + @as(i32, ch - 'a') + 10;
            } else {
                break;
            }
            self.pos += 1;
            digits += 1;
        }
        if (digits < count) {
            return -1;
        }
        return val;
    }

    fn scanNumber(self: *JSONScanner) []const u8 {
        const start = self.pos;
        if (self.text[self.pos] == '0') {
            self.pos += 1;
        } else {
            self.pos += 1;
            while (self.pos < self.text.len and isDigit(self.text[self.pos])) {
                self.pos += 1;
            }
        }
        if (self.pos < self.text.len and self.text[self.pos] == '.') {
            self.pos += 1;
            if (self.pos < self.text.len and isDigit(self.text[self.pos])) {
                self.pos += 1;
                while (self.pos < self.text.len and isDigit(self.text[self.pos])) {
                    self.pos += 1;
                }
            } else {
                self.scan_error = .UnexpectedEndOfNumber;
                return self.text[start..self.pos];
            }
        }
        var end = self.pos;
        if (self.pos < self.text.len and (self.text[self.pos] == 'E' or self.text[self.pos] == 'e')) {
            self.pos += 1;
            if (self.pos < self.text.len and (self.text[self.pos] == '+' or self.text[self.pos] == '-')) {
                self.pos += 1;
            }
            if (self.pos < self.text.len and isDigit(self.text[self.pos])) {
                self.pos += 1;
                while (self.pos < self.text.len and isDigit(self.text[self.pos])) {
                    self.pos += 1;
                }
                end = self.pos;
            } else {
                self.scan_error = .UnexpectedEndOfNumber;
            }
        }
        return self.text[start..end];
    }

    fn appendCodepoint(self: *JSONScanner, cp: u21) void {
        var encoded: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &encoded) catch {
            self.value_buf.appendSlice(self.allocator, replacement_utf8) catch {};
            return;
        };
        self.value_buf.appendSlice(self.allocator, encoded[0..n]) catch {};
    }

    fn scanString(self: *JSONScanner) void {
        const len = self.text.len;
        var start = self.pos;
        self.value_buf.clearRetainingCapacity();
        self.use_buf = false;

        while (true) {
            if (self.pos >= len) {
                if (self.use_buf) {
                    self.value_buf.appendSlice(self.allocator, self.text[start..self.pos]) catch {};
                } else {
                    self.value_slice = self.text[start..self.pos];
                }
                self.scan_error = .UnexpectedEndOfString;
                break;
            }
            const ch = self.text[self.pos];
            if (ch == '"') {
                if (self.use_buf) {
                    self.value_buf.appendSlice(self.allocator, self.text[start..self.pos]) catch {};
                } else {
                    self.value_slice = self.text[start..self.pos];
                }
                self.pos += 1;
                break;
            }
            if (ch == '\\') {
                self.use_buf = true;
                self.value_buf.appendSlice(self.allocator, self.text[start..self.pos]) catch {};
                self.pos += 1;
                if (self.pos >= len) {
                    self.scan_error = .UnexpectedEndOfString;
                    break;
                }
                const ch2 = self.text[self.pos];
                self.pos += 1;
                switch (ch2) {
                    '"' => self.value_buf.append(self.allocator, '"') catch {},
                    '\\' => self.value_buf.append(self.allocator, '\\') catch {},
                    '/' => self.value_buf.append(self.allocator, '/') catch {},
                    'b' => self.value_buf.append(self.allocator, 0x08) catch {},
                    'f' => self.value_buf.append(self.allocator, 0x0C) catch {},
                    'n' => self.value_buf.append(self.allocator, '\n') catch {},
                    'r' => self.value_buf.append(self.allocator, '\r') catch {},
                    't' => self.value_buf.append(self.allocator, '\t') catch {},
                    'u' => {
                        const ch3 = self.scanHexDigits(4, true);
                        if (ch3 >= 0) {
                            const code: u21 = @intCast(ch3);
                            if (code >= 0xD800 and code <= 0xDBFF) {
                                // High surrogate: look ahead for a paired low surrogate `\uXXXX`.
                                const saved_pos = self.pos;
                                var paired = false;
                                if (self.pos + 6 <= len and self.text[self.pos] == '\\' and self.text[self.pos + 1] == 'u') {
                                    self.pos += 2;
                                    const low = self.scanHexDigits(4, true);
                                    if (low >= 0xDC00 and low <= 0xDFFF) {
                                        const scalar: u21 = 0x10000 + ((@as(u21, @intCast(code - 0xD800)) << 10) | @as(u21, @intCast(low - 0xDC00)));
                                        self.appendCodepoint(scalar);
                                        paired = true;
                                    } else {
                                        self.pos = saved_pos;
                                    }
                                }
                                if (!paired) {
                                    self.value_buf.appendSlice(self.allocator, replacement_utf8) catch {};
                                }
                            } else if (code >= 0xDC00 and code <= 0xDFFF) {
                                // Unpaired low surrogate -> U+FFFD.
                                self.value_buf.appendSlice(self.allocator, replacement_utf8) catch {};
                            } else {
                                self.appendCodepoint(code);
                            }
                        } else {
                            self.scan_error = .InvalidUnicode;
                        }
                    },
                    else => {
                        self.scan_error = .InvalidEscapeCharacter;
                    },
                }
                start = self.pos;
                continue;
            }
            if (ch <= 0x1F) {
                if (isLineBreak(ch)) {
                    if (self.use_buf) {
                        self.value_buf.appendSlice(self.allocator, self.text[start..self.pos]) catch {};
                    } else {
                        self.value_slice = self.text[start..self.pos];
                    }
                    self.scan_error = .UnexpectedEndOfString;
                    break;
                } else {
                    self.scan_error = .InvalidCharacter;
                    // mark as error but continue with string
                }
                self.pos += 1;
                continue;
            }
            if (ch >= 0x80) {
                const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
                if (seq_len == 0 or self.pos + seq_len > len or std.unicode.utf8Decode(self.text[self.pos .. self.pos + seq_len]) == error.Utf8InvalidStartByte or (std.unicode.utf8Decode(self.text[self.pos .. self.pos + seq_len]) catch null) == null) {
                    self.use_buf = true;
                    self.value_buf.appendSlice(self.allocator, self.text[start..self.pos]) catch {};
                    self.value_buf.appendSlice(self.allocator, replacement_utf8) catch {};
                    self.scan_error = .InvalidCharacter;
                    self.pos += 1;
                    start = self.pos;
                    continue;
                }
                self.pos += seq_len;
                continue;
            }
            self.pos += 1;
        }
    }

    fn scanNext(self: *JSONScanner) SyntaxKind {
        self.value_slice = "";
        self.value_buf.clearRetainingCapacity();
        self.use_buf = false;
        self.scan_error = .None;

        self.token_offset = self.pos;
        self.line_start_offset = self.line_number;
        self.prev_token_line_start_offset = self.token_line_start_offset;

        const len = self.text.len;
        if (self.pos >= len) {
            self.token_offset = len;
            self.token = .EOF;
            return .EOF;
        }

        const code = self.text[self.pos];
        // trivia: whitespace
        if (isWhiteSpace(code)) {
            const start = self.pos;
            self.pos += 1;
            while (self.pos < len and isWhiteSpace(self.text[self.pos])) {
                self.pos += 1;
            }
            self.value_slice = self.text[start..self.pos];
            self.token = .Trivia;
            return .Trivia;
        }

        // trivia: newlines
        if (isLineBreak(code)) {
            const start = self.pos;
            self.pos += 1;
            if (code == '\r' and self.pos < len and self.text[self.pos] == '\n') {
                self.pos += 1;
            }
            self.value_slice = self.text[start..self.pos];
            self.line_number += 1;
            self.token_line_start_offset = self.pos;
            self.token = .LineBreakTrivia;
            return .LineBreakTrivia;
        }

        switch (code) {
            '{' => {
                self.pos += 1;
                self.token = .OpenBraceToken;
                return .OpenBraceToken;
            },
            '}' => {
                self.pos += 1;
                self.token = .CloseBraceToken;
                return .CloseBraceToken;
            },
            '[' => {
                self.pos += 1;
                self.token = .OpenBracketToken;
                return .OpenBracketToken;
            },
            ']' => {
                self.pos += 1;
                self.token = .CloseBracketToken;
                return .CloseBracketToken;
            },
            ':' => {
                self.pos += 1;
                self.token = .ColonToken;
                return .ColonToken;
            },
            ',' => {
                self.pos += 1;
                self.token = .CommaToken;
                return .CommaToken;
            },
            '"' => {
                self.pos += 1;
                self.scanString();
                self.token = .StringLiteral;
                return .StringLiteral;
            },
            '/' => {
                const start = self.pos;
                // Single-line comment
                if (self.pos + 1 < len and self.text[self.pos + 1] == '/') {
                    self.pos += 2;
                    while (self.pos < len) {
                        const ch = self.text[self.pos];
                        if (isLineBreak(ch)) break;
                        if (ch >= 0x80) {
                            const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
                            if (seq_len == 0 or self.pos + seq_len > len or (std.unicode.utf8Decode(self.text[self.pos .. self.pos + seq_len]) catch null) == null) {
                                self.scan_error = .InvalidCharacter;
                                self.pos += 1;
                                continue;
                            }
                            self.pos += seq_len;
                            continue;
                        }
                        self.pos += 1;
                    }
                    self.value_slice = self.text[start..self.pos];
                    self.token = .LineCommentTrivia;
                    return .LineCommentTrivia;
                }
                // Multi-line comment
                if (self.pos + 1 < len and self.text[self.pos + 1] == '*') {
                    self.pos += 2;
                    var comment_closed = false;
                    while (self.pos + 1 < len) {
                        const ch = self.text[self.pos];
                        if (ch == '*' and self.text[self.pos + 1] == '/') {
                            self.pos += 2;
                            comment_closed = true;
                            break;
                        }
                        if (ch >= 0x80) {
                            const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
                            if (seq_len == 0 or self.pos + seq_len > len or (std.unicode.utf8Decode(self.text[self.pos .. self.pos + seq_len]) catch null) == null) {
                                self.scan_error = .InvalidCharacter;
                                self.pos += 1;
                                continue;
                            }
                            self.pos += seq_len;
                            continue;
                        }
                        self.pos += 1;
                        if (isLineBreak(ch)) {
                            if (ch == '\r' and self.pos < len and self.text[self.pos] == '\n') {
                                self.pos += 1;
                            }
                            self.line_number += 1;
                            self.token_line_start_offset = self.pos;
                        }
                    }
                    if (!comment_closed) {
                        if (self.pos < len) {
                            const tail = self.text[self.pos];
                            if (tail >= 0x80) self.scan_error = .InvalidCharacter;
                            self.pos = len;
                        }
                        self.scan_error = .UnexpectedEndOfComment;
                    }
                    self.value_slice = self.text[start..self.pos];
                    self.token = .BlockCommentTrivia;
                    return .BlockCommentTrivia;
                }
                // just a single slash
                self.value_slice = self.text[start .. start + 1];
                self.pos += 1;
                self.token = .Unknown;
                return .Unknown;
            },
            '-' => {
                const start = self.pos;
                self.pos += 1;
                if (self.pos == len or !isDigit(self.text[self.pos])) {
                    self.value_slice = self.text[start..self.pos];
                    self.token = .Unknown;
                    return .Unknown;
                }
                const num = self.scanNumber();
                // num starts at start + 1 and is contiguous with '-'
                self.value_slice = self.text[start .. start + 1 + num.len];
                self.token = .NumericLiteral;
                return .NumericLiteral;
            },
            '0'...'9' => {
                self.value_slice = self.scanNumber();
                self.token = .NumericLiteral;
                return .NumericLiteral;
            },
            else => {
                while (self.pos < len and isUnknownContentCharacter(self.text[self.pos])) {
                    self.pos += 1;
                }
                if (self.token_offset != self.pos) {
                    self.value_slice = self.text[self.token_offset..self.pos];
                    if (std.mem.eql(u8, self.value_slice, "true")) {
                        self.token = .TrueKeyword;
                        return .TrueKeyword;
                    }
                    if (std.mem.eql(u8, self.value_slice, "false")) {
                        self.token = .FalseKeyword;
                        return .FalseKeyword;
                    }
                    if (std.mem.eql(u8, self.value_slice, "null")) {
                        self.token = .NullKeyword;
                        return .NullKeyword;
                    }
                    self.token = .Unknown;
                    return .Unknown;
                }
                self.value_slice = self.text[self.pos .. self.pos + 1];
                self.pos += 1;
                self.token = .Unknown;
                return .Unknown;
            },
        }
    }
};

pub fn createScanner(allocator: Allocator, text: []const u8, ignore_trivia: bool) JSONScanner {
    return JSONScanner.init(allocator, text, ignore_trivia);
}

fn isWhiteSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn isLineBreak(ch: u8) bool {
    return ch == '\n' or ch == '\r';
}

fn isDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

fn isUnknownContentCharacter(ch: u8) bool {
    if (isWhiteSpace(ch) or isLineBreak(ch)) return false;
    return switch (ch) {
        '}', ']', '{', '[', '"', ':', ',', '/' => false,
        else => true,
    };
}
