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

    pub fn isTokenValueBorrowed(self: *const JSONScanner) bool {
        return !self.use_buf;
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

    /// Scans the next token while skipping horizontal whitespace and line breaks
    /// inline (still returning comment tokens and updating line/column state).
    pub fn scanSkipWhitespace(self: *JSONScanner) SyntaxKind {
        return self.scanCore(true);
    }

    fn scanNextNonTrivia(self: *JSONScanner) SyntaxKind {
        while (true) {
            const result = self.scanCore(true);
            if (result != .LineCommentTrivia and result != .BlockCommentTrivia) {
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
        const text = self.text;
        const len = text.len;
        const start = self.pos;
        var pos = start;
        if (text[pos] == '0') {
            pos += 1;
        } else {
            pos += 1;
            while (pos < len and isDigit(text[pos])) {
                pos += 1;
            }
        }
        if (pos < len and text[pos] == '.') {
            pos += 1;
            if (pos < len and isDigit(text[pos])) {
                pos += 1;
                while (pos < len and isDigit(text[pos])) {
                    pos += 1;
                }
            } else {
                self.pos = pos;
                self.scan_error = .UnexpectedEndOfNumber;
                return text[start..pos];
            }
        }
        var end = pos;
        if (pos < len and (text[pos] == 'E' or text[pos] == 'e')) {
            pos += 1;
            if (pos < len and (text[pos] == '+' or text[pos] == '-')) {
                pos += 1;
            }
            if (pos < len and isDigit(text[pos])) {
                pos += 1;
                while (pos < len and isDigit(text[pos])) {
                    pos += 1;
                }
                end = pos;
            } else {
                self.scan_error = .UnexpectedEndOfNumber;
            }
        }
        self.pos = pos;
        return text[start..end];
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
        const text = self.text;
        const len = text.len;
        const start = self.pos;
        var pos = start;

        const Vec = @Vector(16, u8);
        const v_quote: Vec = @splat('"');
        const v_backslash: Vec = @splat('\\');
        const v_sub20: Vec = @splat(0x20);
        const v_limit60: Vec = @splat(0x60);

        // Fast path for unescaped plain ASCII strings (overwhelmingly common).
        while (pos + 16 <= len) {
            const chunk: Vec = text[pos..][0..16].*;
            const is_special = (chunk == v_quote) | (chunk == v_backslash) | ((chunk -% v_sub20) >= v_limit60);
            const mask: u16 = @bitCast(is_special);
            if (mask != 0) {
                pos += @ctz(mask);
                if (text[pos] == '"') {
                    self.value_slice = text[start..pos];
                    self.pos = pos + 1;
                    return;
                }
                self.pos = pos;
                self.scanStringSlow(start);
                return;
            }
            pos += 16;
        }
        while (pos < len) {
            const ch = text[pos];
            if (ch == '"') {
                self.value_slice = text[start..pos];
                self.pos = pos + 1;
                return;
            }
            if (ch == '\\' or (ch -% 0x20) >= 0x60) break;
            pos += 1;
        }
        self.pos = pos;
        self.scanStringSlow(start);
    }

    noinline fn scanStringSlow(self: *JSONScanner, initial_start: usize) void {
        const text = self.text;
        const len = text.len;
        var start = initial_start;

        const Vec = @Vector(16, u8);
        const v_quote: Vec = @splat('"');
        const v_backslash: Vec = @splat('\\');
        const v_sub20: Vec = @splat(0x20);
        const v_limit60: Vec = @splat(0x60);

        while (true) {
            while (self.pos + 16 <= len) {
                const chunk: Vec = text[self.pos..][0..16].*;
                const is_special = (chunk == v_quote) | (chunk == v_backslash) | ((chunk -% v_sub20) >= v_limit60);
                const mask: u16 = @bitCast(is_special);
                if (mask != 0) {
                    self.pos += @ctz(mask);
                    break;
                }
                self.pos += 16;
            }
            if (self.pos >= len) {
                if (self.use_buf) {
                    self.value_buf.appendSlice(self.allocator, text[start..self.pos]) catch {};
                } else {
                    self.value_slice = text[start..self.pos];
                }
                self.scan_error = .UnexpectedEndOfString;
                break;
            }
            const ch = text[self.pos];
            if (ch >= 0x20 and ch < 0x80 and ch != '"' and ch != '\\') {
                self.pos += 1;
                continue;
            }
            if (ch == '"') {
                if (self.use_buf) {
                    self.value_buf.appendSlice(self.allocator, text[start..self.pos]) catch {};
                } else {
                    self.value_slice = text[start..self.pos];
                }
                self.pos += 1;
                break;
            }
            if (ch == '\\') {
                self.use_buf = true;
                self.value_buf.appendSlice(self.allocator, text[start..self.pos]) catch {};
                self.pos += 1;
                if (self.pos >= len) {
                    self.scan_error = .UnexpectedEndOfString;
                    break;
                }
                const ch2 = text[self.pos];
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
                                if (self.pos + 6 <= len and text[self.pos] == '\\' and text[self.pos + 1] == 'u') {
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
                        self.value_buf.appendSlice(self.allocator, text[start..self.pos]) catch {};
                    } else {
                        self.value_slice = text[start..self.pos];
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
                const valid_utf8 = seq_len > 0 and self.pos + seq_len <= len and
                    (std.unicode.utf8Decode(text[self.pos .. self.pos + seq_len]) catch null) != null;
                if (!valid_utf8) {
                    self.use_buf = true;
                    self.value_buf.appendSlice(self.allocator, text[start..self.pos]) catch {};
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
        return self.scanCore(false);
    }

    inline fn scanCore(self: *JSONScanner, comptime skip_ws: bool) SyntaxKind {
        self.value_slice = "";
        if (self.use_buf) {
            self.value_buf.clearRetainingCapacity();
            self.use_buf = false;
        }
        self.scan_error = .None;

        const text = self.text;
        const len = text.len;
        var pos = self.pos;

        if (skip_ws) {
            const Vec = @Vector(16, u8);
            const v_space: Vec = @splat(' ');
            while (pos < len) {
                const c = text[pos];
                if (c == ' ') {
                    pos += 1;
                    if (pos + 16 <= len and text[pos] == ' ') {
                        while (pos + 16 <= len) {
                            const chunk: Vec = text[pos..][0..16].*;
                            const mask: u16 = @bitCast(chunk != v_space);
                            if (mask != 0) {
                                pos += @ctz(mask);
                                break;
                            }
                            pos += 16;
                        }
                    }
                    while (pos < len and text[pos] == ' ') : (pos += 1) {}
                } else if (c == '\n') {
                    pos += 1;
                    self.line_number += 1;
                    self.token_line_start_offset = pos;
                } else if (c == '\t') {
                    pos += 1;
                } else if (c == '\r') {
                    pos += 1;
                    if (pos < len and text[pos] == '\n') pos += 1;
                    self.line_number += 1;
                    self.token_line_start_offset = pos;
                } else {
                    break;
                }
            }
            self.pos = pos;
        }

        self.token_offset = pos;
        self.line_start_offset = self.line_number;
        self.prev_token_line_start_offset = self.token_line_start_offset;

        if (pos >= len) {
            self.token_offset = len;
            self.token = .EOF;
            return .EOF;
        }

        const code = text[pos];
        if (!skip_ws) {
            // trivia: whitespace
            if (isWhiteSpace(code)) {
                var cur = pos + 1;
                while (cur < len and isWhiteSpace(text[cur])) {
                    cur += 1;
                }
                self.pos = cur;
                self.value_slice = text[pos..cur];
                self.token = .Trivia;
                return .Trivia;
            }

            // trivia: newlines
            if (isLineBreak(code)) {
                var cur = pos + 1;
                if (code == '\r' and cur < len and text[cur] == '\n') {
                    cur += 1;
                }
                self.pos = cur;
                self.value_slice = text[pos..cur];
                self.line_number += 1;
                self.token_line_start_offset = cur;
                self.token = .LineBreakTrivia;
                return .LineBreakTrivia;
            }
        }

        switch (code) {
            '{' => {
                self.pos = pos + 1;
                self.token = .OpenBraceToken;
                return .OpenBraceToken;
            },
            '}' => {
                self.pos = pos + 1;
                self.token = .CloseBraceToken;
                return .CloseBraceToken;
            },
            '[' => {
                self.pos = pos + 1;
                self.token = .OpenBracketToken;
                return .OpenBracketToken;
            },
            ']' => {
                self.pos = pos + 1;
                self.token = .CloseBracketToken;
                return .CloseBracketToken;
            },
            ':' => {
                self.pos = pos + 1;
                self.token = .ColonToken;
                return .ColonToken;
            },
            ',' => {
                self.pos = pos + 1;
                self.token = .CommaToken;
                return .CommaToken;
            },
            '"' => {
                self.pos = pos + 1;
                self.scanString();
                self.token = .StringLiteral;
                return .StringLiteral;
            },
            '/' => return self.scanCommentOrSlash(),
            '-' => {
                self.pos = pos + 1;
                if (pos + 1 == len or !isDigit(text[pos + 1])) {
                    self.value_slice = text[pos .. pos + 1];
                    self.token = .Unknown;
                    return .Unknown;
                }
                const num = self.scanNumber();
                // num starts at pos + 1 and is contiguous with '-'
                self.value_slice = text[pos .. pos + 1 + num.len];
                self.token = .NumericLiteral;
                return .NumericLiteral;
            },
            '0'...'9' => {
                self.value_slice = self.scanNumber();
                self.token = .NumericLiteral;
                return .NumericLiteral;
            },
            't' => {
                if (pos + 4 <= len and std.mem.eql(u8, text[pos .. pos + 4], "true") and
                    (pos + 4 == len or !isUnknownContentCharacter(text[pos + 4])))
                {
                    self.value_slice = text[pos .. pos + 4];
                    self.pos = pos + 4;
                    self.token = .TrueKeyword;
                    return .TrueKeyword;
                }
                return self.scanUnknownOrKeyword(len);
            },
            'f' => {
                if (pos + 5 <= len and std.mem.eql(u8, text[pos .. pos + 5], "false") and
                    (pos + 5 == len or !isUnknownContentCharacter(text[pos + 5])))
                {
                    self.value_slice = text[pos .. pos + 5];
                    self.pos = pos + 5;
                    self.token = .FalseKeyword;
                    return .FalseKeyword;
                }
                return self.scanUnknownOrKeyword(len);
            },
            'n' => {
                if (pos + 4 <= len and std.mem.eql(u8, text[pos .. pos + 4], "null") and
                    (pos + 4 == len or !isUnknownContentCharacter(text[pos + 4])))
                {
                    self.value_slice = text[pos .. pos + 4];
                    self.pos = pos + 4;
                    self.token = .NullKeyword;
                    return .NullKeyword;
                }
                return self.scanUnknownOrKeyword(len);
            },
            else => return self.scanUnknownOrKeyword(len),
        }
    }

    fn scanCommentOrSlash(self: *JSONScanner) SyntaxKind {
        const text = self.text;
        const len = text.len;
        const start = self.pos;
        // Single-line comment
        if (self.pos + 1 < len and text[self.pos + 1] == '/') {
            self.pos += 2;
            while (self.pos < len) {
                const ch = text[self.pos];
                if (isLineBreak(ch)) break;
                if (ch >= 0x80) {
                    const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
                    if (seq_len == 0 or self.pos + seq_len > len or (std.unicode.utf8Decode(text[self.pos .. self.pos + seq_len]) catch null) == null) {
                        self.scan_error = .InvalidCharacter;
                        self.pos += 1;
                        continue;
                    }
                    self.pos += seq_len;
                    continue;
                }
                self.pos += 1;
            }
            self.value_slice = text[start..self.pos];
            self.token = .LineCommentTrivia;
            return .LineCommentTrivia;
        }
        // Multi-line comment
        if (self.pos + 1 < len and text[self.pos + 1] == '*') {
            self.pos += 2;
            var comment_closed = false;
            while (self.pos + 1 < len) {
                const ch = text[self.pos];
                if (ch == '*' and text[self.pos + 1] == '/') {
                    self.pos += 2;
                    comment_closed = true;
                    break;
                }
                if (ch >= 0x80) {
                    const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
                    if (seq_len == 0 or self.pos + seq_len > len or (std.unicode.utf8Decode(text[self.pos .. self.pos + seq_len]) catch null) == null) {
                        self.scan_error = .InvalidCharacter;
                        self.pos += 1;
                        continue;
                    }
                    self.pos += seq_len;
                    continue;
                }
                self.pos += 1;
                if (isLineBreak(ch)) {
                    if (ch == '\r' and self.pos < len and text[self.pos] == '\n') {
                        self.pos += 1;
                    }
                    self.line_number += 1;
                    self.token_line_start_offset = self.pos;
                }
            }
            if (!comment_closed) {
                if (self.pos < len) {
                    const tail = text[self.pos];
                    if (tail >= 0x80) self.scan_error = .InvalidCharacter;
                    self.pos = len;
                }
                self.scan_error = .UnexpectedEndOfComment;
            }
            self.value_slice = text[start..self.pos];
            self.token = .BlockCommentTrivia;
            return .BlockCommentTrivia;
        }
        // just a single slash
        self.value_slice = text[start .. start + 1];
        self.pos += 1;
        self.token = .Unknown;
        return .Unknown;
    }

    fn scanUnknownOrKeyword(self: *JSONScanner, len: usize) SyntaxKind {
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
