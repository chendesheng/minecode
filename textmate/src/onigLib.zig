// Port of `vscode-textmate/src/onigLib.ts` (microsoft/vscode-textmate
// v9.3.2), plus the libonig-backed implementation used by this standalone
// package.
//
// Adaptation notes:
//  * `vscode-textmate` receives an `IOnigLib` from the host (normally
//    `vscode-oniguruma`). This package has no host to inject one into, so
//    `OnigLib` is a concrete libonig binding and `IOnigLib` remains available
//    for callers that provide their own scanner.
//  * Use Oniguruma's default syntax as in vscode-oniguruma. Ruby syntax
//    rejects variable-length lookbehind used by grammars such as C#.
//  * vscode-oniguruma converts between the JS UTF-16 string and the UTF-8
//    bytes Oniguruma matches. `OnigString` performs the same conversion and
//    returns UTF-16 capture offsets, keeping all tokenizer indices identical
//    to the TypeScript implementation. `textmate.zig`, by contrast, exposes
//    UTF-8 byte offsets.
//  * `findNextMatchSync` returns owned capture slices; callers release them
//    with `Match.deinit`.
const std = @import("std");
const c = @import("c_onig");
const Allocator = std.mem.Allocator;

pub const OffsetEncoding = enum {
    /// Upstream `vscode-textmate` / JavaScript UTF-16 code-unit offsets.
    utf16,
    /// Native UTF-8 byte offsets directly from Oniguruma with zero UTF-16
    /// offset tables or conversions.
    utf8,
};

pub const FindOption = struct {
    pub const none: u32 = 0;
    /// `ONIG_OPTION_NOT_BEGIN_STRING`: the start is not the beginning of the
    /// string (`\A` fails).
    pub const not_begin_string: u32 = 1;
    /// `ONIG_OPTION_NOT_END_STRING`: the end is not the end of the string
    /// (`\z`/`\Z` fail).
    pub const not_end_string: u32 = 2;
    /// `ONIG_OPTION_NOT_BEGIN_POSITION`: the start position is not the
    /// beginning (`\G` fails).
    pub const not_begin_position: u32 = 4;
    pub const debug_call: u32 = 8;
};

pub const CaptureIndex = struct {
    start: usize,
    end: usize,
    length: usize,
};

pub const CaptureBuffer = struct {
    inline_buf: [32]CaptureIndex = undefined,
    slice: []CaptureIndex = &.{},
    heap_allocated: bool = false,

    pub fn deinit(self: *const CaptureBuffer, allocator: Allocator) void {
        if (self.heap_allocated) allocator.free(self.slice);
    }

    pub fn prepare(self: *CaptureBuffer, allocator: Allocator, count: usize) ![]CaptureIndex {
        if (self.heap_allocated) {
            allocator.free(self.slice);
            self.heap_allocated = false;
        }
        if (count <= self.inline_buf.len) {
            self.slice = self.inline_buf[0..count];
        } else {
            self.slice = try allocator.alloc(CaptureIndex, count);
            self.heap_allocated = true;
        }
        return self.slice;
    }

    pub fn copyFrom(self: *CaptureBuffer, allocator: Allocator, src: []const CaptureIndex) !void {
        const dst = try self.prepare(allocator, src.len);
        @memcpy(dst, src);
    }
};

pub const Match = struct {
    index: usize,
    capture_indices: []CaptureIndex,

    pub fn deinit(self: *const Match, allocator: Allocator) void {
        allocator.free(self.capture_indices);
    }
};

/// A UTF-8 string prepared for Oniguruma, with the same UTF-16/UTF-8 offset
/// maps used by `vscode-oniguruma`.
///
/// `content` is the original UTF-8 text (including the trailing `\n` the
/// tokenizer adds). All public offsets in this package are UTF-16 code units.
pub const OnigString = struct {
    allocator: Allocator,
    content: []const u8,
    utf16_len: usize,
    utf16_to_utf8: ?[]u32,
    utf8_to_utf16: ?[]u32,
    /// Bitmask of ASCII bytes (`< 128`) present in `content`, used by
    /// `OnigScanner`'s compile-time required-ASCII prefilter.
    ascii_mask: u128 = 0,
    has_ascii_mask: bool = false,
    /// Non-zero unique identifier assigned by the owning `Grammar` for
    /// `OnigScanner`'s per-string match cache (matching `vscode-oniguruma`).
    /// Zero disables caching (used by standalone `OnigString.init` callers).
    id: u64 = 0,

    fn computeAsciiMask(content: []const u8) u128 {
        var mask: u128 = 0;
        for (content) |byte| {
            if (byte < 0x80) mask |= @as(u128, 1) << @intCast(byte);
        }
        return mask;
    }

    pub fn init(allocator: Allocator, text: []const u8) !*OnigString {
        const content = try allocator.dupe(u8, text);
        errdefer allocator.free(content);

        const built = try initBorrowed(allocator, content);
        errdefer {
            if (built.utf16_to_utf8) |map| allocator.free(map);
            if (built.utf8_to_utf16) |map| allocator.free(map);
        }

        const result = try allocator.create(OnigString);
        result.* = built;
        return result;
    }

    /// Zero-copy, zero-allocation borrowed UTF-8 view directly referencing the
    /// caller's immutable target buffer without building UTF-16 offset maps.
    /// All capture/token indices are native UTF-8 byte offsets.
    pub fn initBorrowedUtf8(content: []const u8, id: u64) OnigString {
        return .{
            .allocator = undefined,
            .content = content,
            .utf16_len = content.len,
            .utf16_to_utf8 = null,
            .utf8_to_utf16 = null,
            .ascii_mask = computeAsciiMask(content),
            .has_ascii_mask = true,
            .id = id,
        };
    }

    /// Builds an `OnigString` value that borrows `content` without copying it.
    /// Any UTF-16/UTF-8 offset maps needed for non-ASCII content are allocated
    /// with `allocator`. Do not call `deinit` on a borrowed `OnigString`.
    pub fn initBorrowed(allocator: Allocator, content: []const u8) !OnigString {
        var is_ascii = true;
        var ascii_mask: u128 = 0;
        for (content) |byte| {
            if (byte >= 0x80) {
                is_ascii = false;
                break;
            }
            ascii_mask |= @as(u128, 1) << @intCast(byte);
        }
        if (is_ascii) {
            return .{
                .allocator = allocator,
                .content = content,
                .utf16_len = content.len,
                .utf16_to_utf8 = null,
                .utf8_to_utf16 = null,
                .ascii_mask = ascii_mask,
                .has_ascii_mask = true,
            };
        }

        // For valid UTF-8, utf16_len <= content.len always holds (1-3 UTF-8
        // bytes map to 1 UTF-16 unit, 4 UTF-8 bytes map to 2 UTF-16 units), so
        // both offset maps can be built in a single UTF-8 pass.
        const utf16_to_utf8 = try allocator.alloc(u32, content.len + 1);
        errdefer allocator.free(utf16_to_utf8);
        const utf8_to_utf16 = try allocator.alloc(u32, content.len + 1);
        errdefer allocator.free(utf8_to_utf16);

        ascii_mask = 0;
        var utf16_index: usize = 0;
        var index: usize = 0;
        while (index < content.len) {
            const byte = content[index];
            if (byte < 0x80) {
                ascii_mask |= @as(u128, 1) << @intCast(byte);
                utf16_to_utf8[utf16_index] = @intCast(index);
                utf8_to_utf16[index] = @intCast(utf16_index);
                utf16_index += 1;
                index += 1;
                continue;
            }
            const sequence_length = std.unicode.utf8ByteSequenceLength(byte) catch
                return error.InvalidUtf8;
            if (index + sequence_length > content.len) return error.InvalidUtf8;
            const codepoint = std.unicode.utf8Decode(content[index .. index + sequence_length]) catch
                return error.InvalidUtf8;
            const width: usize = if (codepoint > 0xFFFF) 2 else 1;

            if (width == 2) {
                utf16_to_utf8[utf16_index] = @intCast(index);
                utf16_to_utf8[utf16_index + 1] = @intCast(index);
            } else {
                utf16_to_utf8[utf16_index] = @intCast(index);
            }

            var byte_index: usize = 0;
            while (byte_index < sequence_length) : (byte_index += 1) {
                utf8_to_utf16[index + byte_index] = @intCast(utf16_index);
            }
            utf16_index += width;
            index += sequence_length;
        }
        utf16_to_utf8[utf16_index] = @intCast(content.len);
        utf8_to_utf16[content.len] = @intCast(utf16_index);

        return .{
            .allocator = allocator,
            .content = content,
            .utf16_len = utf16_index,
            .utf16_to_utf8 = utf16_to_utf8,
            .utf8_to_utf16 = utf8_to_utf16,
            .ascii_mask = ascii_mask,
            .has_ascii_mask = true,
        };
    }

    /// Returns a zero-allocation borrowed prefix view `0..utf16_end` sharing
    /// this string's backing bytes and offset maps. Pass a distinct `new_id`
    /// so `OnigScanner`'s per-string cache never conflates the prefix with the
    /// full line.
    pub fn prefixUtf16(self: *const OnigString, utf16_end: usize, new_id: u64) OnigString {
        const clamped_utf16 = @min(utf16_end, self.utf16_len);
        const utf8_end = self.utf16ToUtf8(clamped_utf16);
        return .{
            .allocator = self.allocator,
            .content = self.content[0..utf8_end],
            .utf16_len = clamped_utf16,
            .utf16_to_utf8 = self.utf16_to_utf8,
            .utf8_to_utf16 = self.utf8_to_utf16,
            .ascii_mask = 0,
            .has_ascii_mask = false,
            .id = new_id,
        };
    }

    pub fn deinit(self: *OnigString) void {
        if (self.utf16_to_utf8) |map| self.allocator.free(map);
        if (self.utf8_to_utf16) |map| self.allocator.free(map);
        self.allocator.free(self.content);
        self.allocator.destroy(self);
    }

    pub fn utf16ToUtf8(self: *const OnigString, index: usize) usize {
        if (self.utf16_to_utf8) |map| {
            if (index >= self.utf16_len) return self.content.len;
            return map[index];
        }
        return @min(index, self.content.len);
    }

    pub fn utf8ToUtf16(self: *const OnigString, index: usize) usize {
        if (self.utf8_to_utf16) |map| {
            if (index >= self.content.len) return self.utf16_len;
            return map[index];
        }
        return @min(index, self.utf16_len);
    }

    /// `String.prototype.substring(start, end)` in UTF-16 coordinates.
    pub fn sliceUtf16(self: *const OnigString, start: usize, end: usize) []const u8 {
        const utf8_start = self.utf16ToUtf8(start);
        const utf8_end = self.utf16ToUtf8(end);
        if (utf8_end <= utf8_start) return self.content[utf8_start..utf8_start];
        return self.content[utf8_start..utf8_end];
    }
};

fn hasGAnchor(source: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < source.len) : (i += 1) {
        if (source[i] == '\\') {
            if (source[i + 1] == 'G') return true;
            i += 1;
        }
    }
    return false;
}

pub const AsciiFilter = struct {
    /// Every bit set here MUST appear in any string that matches the regex.
    must_all: u128 = 0,
    /// If non-zero, at least one bit set here MUST appear in any matching string.
    must_any: u128 = 0,
};

const ascii_digits_mask: u128 = blk: {
    var m: u128 = 0;
    var ch: u7 = '0';
    while (ch <= '9') : (ch += 1) m |= @as(u128, 1) << ch;
    break :blk m;
};

fn asciiBit(ch: u8) u128 {
    return @as(u128, 1) << @intCast(ch);
}

fn combineSeq(a: AsciiFilter, b: AsciiFilter) AsciiFilter {
    const must_all = a.must_all | b.must_all;
    const must_any = if (a.must_any == 0)
        b.must_any
    else if (b.must_any == 0)
        a.must_any
    else if (@popCount(a.must_any) <= @popCount(b.must_any))
        a.must_any
    else
        b.must_any;
    return .{ .must_all = must_all, .must_any = must_any };
}

fn combineAlt(a: AsciiFilter, b: AsciiFilter) AsciiFilter {
    const must_all = a.must_all & b.must_all;
    const must_any = if (a.must_any == 0 or b.must_any == 0) 0 else (a.must_any | b.must_any);
    return .{ .must_all = must_all, .must_any = must_any };
}

/// Conservative compile-time analyzer deriving required ASCII byte bitmasks
/// for an Oniguruma regular expression. Never produces a false
/// negative: bails out to `{ .must_all = 0, .must_any = 0 }` whenever a
/// construct could make requirements case-insensitive, non-ASCII, or ambiguous
/// (such as `(?i)`, mid-pattern flag toggles, nested char classes, or
/// multi-character escapes).
pub fn analyzeRequiredAscii(source: []const u8) AsciiFilter {
    if (source.len == 0) return .{};

    var parser = AsciiParser{ .src = source };
    if (std.mem.startsWith(u8, source, "(?x)")) {
        parser.extended = true;
        parser.pos = 4;
    }

    var result = parser.parseAlt(0);
    if (parser.bailed or parser.pos != source.len) return .{};
    // If `must_all` already covers a bit in `must_any`, the second test is redundant.
    if ((result.must_all & result.must_any) != 0) result.must_any = 0;
    return result;
}

const AsciiParser = struct {
    src: []const u8,
    pos: usize = 0,
    extended: bool = false,
    bailed: bool = false,

    const max_depth: usize = 64;

    fn skipWsAndComments(self: *AsciiParser) void {
        if (!self.extended) return;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0C or ch == 0x0B) {
                self.pos += 1;
            } else if (ch == '#') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn parseAlt(self: *AsciiParser, depth: usize) AsciiFilter {
        if (depth >= max_depth) {
            self.bailed = true;
            return .{};
        }
        var acc = self.parseSeq(depth);
        while (!self.bailed and self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            const rhs = self.parseSeq(depth);
            acc = combineAlt(acc, rhs);
        }
        return acc;
    }

    fn parseSeq(self: *AsciiParser, depth: usize) AsciiFilter {
        var acc = AsciiFilter{};
        while (!self.bailed) {
            self.skipWsAndComments();
            if (self.pos >= self.src.len) break;
            const ch = self.src[self.pos];
            if (ch == ')' or ch == '|') break;

            var atom = self.parseAtom(depth);
            if (self.bailed) return .{};

            self.skipWsAndComments();
            if (self.pos < self.src.len) {
                switch (self.src[self.pos]) {
                    '?', '*' => {
                        atom = .{};
                        self.pos += 1;
                        self.skipQuantifierModifier();
                    },
                    '+' => {
                        self.pos += 1;
                        self.skipQuantifierModifier();
                    },
                    '{' => {
                        if (self.parseBraceQuantifier()) |min_count| {
                            if (min_count == 0) atom = .{};
                            self.skipQuantifierModifier();
                        }
                    },
                    else => {},
                }
            }
            acc = combineSeq(acc, atom);
        }
        return acc;
    }

    fn skipQuantifierModifier(self: *AsciiParser) void {
        self.skipWsAndComments();
        if (self.pos < self.src.len and (self.src[self.pos] == '?' or self.src[self.pos] == '+')) {
            self.pos += 1;
        }
    }

    /// Attempts to parse `{m}`, `{m,}`, `{m,n}`, or `{,n}`. Returns `min_count`
    /// and advances `self.pos` past `}` if valid; otherwise leaves `self.pos`
    /// unchanged and returns `null` (so `{` is parsed as a literal).
    fn parseBraceQuantifier(self: *AsciiParser) ?usize {
        var cursor = self.pos + 1;
        var min_val: usize = 0;
        var has_min = false;
        while (cursor < self.src.len and std.ascii.isDigit(self.src[cursor])) : (cursor += 1) {
            has_min = true;
            min_val = min_val *| 10 +| (self.src[cursor] - '0');
        }
        if (cursor < self.src.len and self.src[cursor] == '}') {
            if (!has_min) return null;
            self.pos = cursor + 1;
            return min_val;
        }
        if (cursor >= self.src.len or self.src[cursor] != ',') return null;
        cursor += 1;
        var has_max = false;
        while (cursor < self.src.len and std.ascii.isDigit(self.src[cursor])) : (cursor += 1) {
            has_max = true;
        }
        if (!has_min and !has_max) return null;
        if (cursor >= self.src.len or self.src[cursor] != '}') return null;
        self.pos = cursor + 1;
        return if (has_min) min_val else 0;
    }

    fn parseAtom(self: *AsciiParser, depth: usize) AsciiFilter {
        const ch = self.src[self.pos];
        switch (ch) {
            '(' => return self.parseGroup(depth),
            '[' => return self.parseCharClass(),
            '\\' => return self.parseEscape(),
            '.', '^', '$' => {
                self.pos += 1;
                return .{};
            },
            '?', '*', '+' => {
                // Unexpected leading quantifier; bail conservatively.
                self.bailed = true;
                return .{};
            },
            else => {
                self.pos += 1;
                if (ch < 0x80) {
                    const bit = asciiBit(ch);
                    return .{ .must_all = bit, .must_any = bit };
                }
                return .{};
            },
        }
    }

    fn parseGroup(self: *AsciiParser, depth: usize) AsciiFilter {
        self.pos += 1; // consume '('
        if (self.pos < self.src.len and self.src[self.pos] == '?') {
            self.pos += 1;
            if (self.pos >= self.src.len) {
                self.bailed = true;
                return .{};
            }
            const tag = self.src[self.pos];
            if (tag == ':' or tag == '>') {
                self.pos += 1;
                const inner = self.parseAlt(depth + 1);
                if (self.bailed or self.pos >= self.src.len or self.src[self.pos] != ')') {
                    self.bailed = true;
                    return .{};
                }
                self.pos += 1;
                return inner;
            }
            if (tag == '#') {
                // Inline comment (?#...)
                self.pos += 1;
                while (self.pos < self.src.len) : (self.pos += 1) {
                    if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                        self.pos += 1;
                    } else if (self.src[self.pos] == ')') {
                        self.pos += 1;
                        return .{};
                    }
                }
                self.bailed = true;
                return .{};
            }
            if (tag == '=' or tag == '!') {
                // Lookahead: skip balanced group, treat as zero-width `.{}`.
                self.pos += 1;
                self.skipBalancedGroupBody();
                return .{};
            }
            if (tag == '<') {
                self.pos += 1;
                if (self.pos >= self.src.len) {
                    self.bailed = true;
                    return .{};
                }
                if (self.src[self.pos] == '=' or self.src[self.pos] == '!') {
                    // Lookbehind: skip balanced group, treat as `.{}`.
                    self.pos += 1;
                    self.skipBalancedGroupBody();
                    return .{};
                }
                // Named capture group `(?<name>...)`
                while (self.pos < self.src.len and self.src[self.pos] != '>') : (self.pos += 1) {}
                if (self.pos >= self.src.len) {
                    self.bailed = true;
                    return .{};
                }
                self.pos += 1; // consume '>'
                const inner = self.parseAlt(depth + 1);
                if (self.bailed or self.pos >= self.src.len or self.src[self.pos] != ')') {
                    self.bailed = true;
                    return .{};
                }
                self.pos += 1;
                return inner;
            }
            // Any mode flag toggle `(?i...)`, `(?-x...)`, `(?m...)`, conditional, etc.: bail out.
            self.bailed = true;
            return .{};
        }

        const inner = self.parseAlt(depth + 1);
        if (self.bailed or self.pos >= self.src.len or self.src[self.pos] != ')') {
            self.bailed = true;
            return .{};
        }
        self.pos += 1;
        return inner;
    }

    fn skipBalancedGroupBody(self: *AsciiParser) void {
        var paren_depth: usize = 1;
        var in_class = false;
        while (self.pos < self.src.len and paren_depth > 0) {
            const ch = self.src[self.pos];
            if (ch == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
                continue;
            }
            if (in_class) {
                if (ch == '[') {
                    // Nested Ruby char class or POSIX class inside lookaround: bail conservatively.
                    self.bailed = true;
                    return;
                }
                if (ch == ']') in_class = false;
                self.pos += 1;
                continue;
            }
            if (self.extended and ch == '#') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
                continue;
            }
            if (ch == '[') {
                in_class = true;
                self.pos += 1;
                if (self.pos < self.src.len and self.src[self.pos] == '^') self.pos += 1;
                if (self.pos < self.src.len and self.src[self.pos] == ']') self.pos += 1;
                continue;
            }
            if (ch == '(') {
                if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '?') {
                    if (self.pos + 2 < self.src.len) {
                        const t = self.src[self.pos + 2];
                        if (t != ':' and t != '>' and t != '=' and t != '!' and t != '<' and t != '#') {
                            // Mode flag inside lookaround could leak or behave subtly: bail.
                            self.bailed = true;
                            return;
                        }
                    }
                }
                paren_depth += 1;
            } else if (ch == ')') {
                paren_depth -= 1;
            }
            self.pos += 1;
        }
        if (paren_depth != 0) self.bailed = true;
    }

    fn parseEscape(self: *AsciiParser) AsciiFilter {
        self.pos += 1; // consume '\\'
        if (self.pos >= self.src.len) {
            self.bailed = true;
            return .{};
        }
        const ch = self.src[self.pos];
        self.pos += 1;
        switch (ch) {
            'n' => {
                const bit = asciiBit('\n');
                return .{ .must_all = bit, .must_any = bit };
            },
            'r' => {
                const bit = asciiBit('\r');
                return .{ .must_all = bit, .must_any = bit };
            },
            't' => {
                const bit = asciiBit('\t');
                return .{ .must_all = bit, .must_any = bit };
            },
            'f' => {
                const bit = asciiBit(0x0C);
                return .{ .must_all = bit, .must_any = bit };
            },
            'v' => {
                const bit = asciiBit(0x0B);
                return .{ .must_all = bit, .must_any = bit };
            },
            'd' => return .{ .must_all = 0, .must_any = ascii_digits_mask },
            'b', 'B', 'A', 'Z', 'z', 'G', 'w', 'W', 's', 'S', 'D', 'h', 'H', 'R', 'X', 'K' => return .{},
            else => {
                if (ch < 0x80 and !std.ascii.isAlphanumeric(ch)) {
                    const bit = asciiBit(ch);
                    return .{ .must_all = bit, .must_any = bit };
                }
                // Backreferences, \p{...}, \xHH, \uHHHH, \g<...>, \k<...>, etc.: bail conservatively.
                self.bailed = true;
                return .{};
            },
        }
    }

    fn parseCharClass(self: *AsciiParser) AsciiFilter {
        self.pos += 1; // consume '['
        var negated = false;
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            negated = true;
            self.pos += 1;
        }

        var mask: u128 = 0;
        var unknown = negated;
        var first = true;
        var prev_literal: ?u8 = null;

        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ']' and !first) {
                self.pos += 1;
                if (unknown or mask == 0) return .{};
                if (@popCount(mask) == 1) return .{ .must_all = mask, .must_any = mask };
                return .{ .must_all = 0, .must_any = mask };
            }
            first = false;

            if (ch == '[') {
                // Nested Ruby char class or POSIX class `[:...:]`: bail whole pattern.
                self.bailed = true;
                return .{};
            }
            if (ch == '&' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '&') {
                // Ruby char-class intersection `&&`: bail whole pattern.
                self.bailed = true;
                return .{};
            }

            if (ch == '-' and prev_literal != null and self.pos + 1 < self.src.len and self.src[self.pos + 1] != ']') {
                self.pos += 1; // consume '-'
                const range_end = self.readClassSingleChar();
                if (self.bailed) return .{};
                if (range_end) |end_ch| {
                    if (prev_literal.? <= end_ch and end_ch < 0x80) {
                        var c_val: usize = prev_literal.?;
                        while (c_val <= end_ch) : (c_val += 1) {
                            mask |= @as(u128, 1) << @intCast(c_val);
                        }
                    } else {
                        unknown = true;
                    }
                } else {
                    unknown = true;
                }
                prev_literal = null;
                continue;
            }

            if (ch == '\\') {
                self.pos += 1;
                if (self.pos >= self.src.len) {
                    self.bailed = true;
                    return .{};
                }
                const esc = self.src[self.pos];
                self.pos += 1;
                switch (esc) {
                    'n' => {
                        mask |= asciiBit('\n');
                        prev_literal = '\n';
                    },
                    'r' => {
                        mask |= asciiBit('\r');
                        prev_literal = '\r';
                    },
                    't' => {
                        mask |= asciiBit('\t');
                        prev_literal = '\t';
                    },
                    'f' => {
                        mask |= asciiBit(0x0C);
                        prev_literal = 0x0C;
                    },
                    'v' => {
                        mask |= asciiBit(0x0B);
                        prev_literal = 0x0B;
                    },
                    'd' => {
                        mask |= ascii_digits_mask;
                        prev_literal = null;
                    },
                    'w', 'W', 's', 'S', 'D', 'h', 'H' => {
                        unknown = true;
                        prev_literal = null;
                    },
                    else => {
                        if (esc < 0x80 and !std.ascii.isAlphanumeric(esc)) {
                            mask |= asciiBit(esc);
                            prev_literal = esc;
                        } else {
                            // \p{...}, \xHH, \uHHHH, \cX, etc.: bail conservatively.
                            self.bailed = true;
                            return .{};
                        }
                    },
                }
                continue;
            }

            self.pos += 1;
            if (ch < 0x80) {
                mask |= asciiBit(ch);
                prev_literal = ch;
            } else {
                unknown = true;
                prev_literal = null;
            }
        }

        self.bailed = true;
        return .{};
    }

    fn readClassSingleChar(self: *AsciiParser) ?u8 {
        if (self.pos >= self.src.len) {
            self.bailed = true;
            return null;
        }
        const ch = self.src[self.pos];
        if (ch == '[') {
            self.bailed = true;
            return null;
        }
        if (ch == '\\') {
            self.pos += 1;
            if (self.pos >= self.src.len) {
                self.bailed = true;
                return null;
            }
            const esc = self.src[self.pos];
            self.pos += 1;
            return switch (esc) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'f' => 0x0C,
                'v' => 0x0B,
                else => if (esc < 0x80 and !std.ascii.isAlphanumeric(esc)) esc else blk: {
                    self.bailed = true;
                    break :blk null;
                },
            };
        }
        self.pos += 1;
        return if (ch < 0x80) ch else null;
    }
};

pub const RegexId = u32;

pub const CompiledRegex = struct {
    regex: c.OnigRegex,
    region: *c.OnigRegion,
    must_all: u128 = 0,
    must_any: u128 = 0,
    str_id: u64 = 0,
    search_start: usize = 0,
    match_pos: usize = 0,
    options: u32 = 0,
    matched: bool = false,
    has_g_anchor: bool = false,

    fn compile(source: []const u8) !CompiledRegex {
        var regex: c.OnigRegex = null;
        var error_info: c.OnigErrorInfo = undefined;
        const status = c.onig_new(
            &regex,
            source.ptr,
            source.ptr + source.len,
            c.ONIG_OPTION_CAPTURE_GROUP,
            @ptrCast(@alignCast(c.ONIG_ENCODING_UTF8())),
            c.ONIG_SYNTAX_DEFAULT(),
            &error_info,
        );
        if (status != c.ONIG_NORMAL) {
            // The system Oniguruma may be older than the one bundled by
            // vscode-oniguruma and reject a grammar pattern it cannot
            // parse. Preserve resilience by installing a never-matching
            // placeholder.
            const placeholder = "(?!)";
            var placeholder_regex: c.OnigRegex = null;
            var placeholder_error: c.OnigErrorInfo = undefined;
            const placeholder_status = c.onig_new(
                &placeholder_regex,
                placeholder.ptr,
                placeholder.ptr + placeholder.len,
                c.ONIG_OPTION_CAPTURE_GROUP,
                @ptrCast(@alignCast(c.ONIG_ENCODING_UTF8())),
                c.ONIG_SYNTAX_DEFAULT(),
                &placeholder_error,
            );
            if (placeholder_status != c.ONIG_NORMAL) return error.OnigCompileError;
            return .{
                .regex = placeholder_regex,
                .region = c.onig_region_new(),
                .has_g_anchor = false,
            };
        }
        const filter = analyzeRequiredAscii(source);
        return .{
            .regex = regex,
            .region = c.onig_region_new(),
            .must_all = filter.must_all,
            .must_any = filter.must_any,
            .has_g_anchor = hasGAnchor(source),
        };
    }

    fn deinit(self: *CompiledRegex) void {
        c.onig_free(self.regex);
        c.onig_region_free(self.region, 1);
    }
};

/// Grammar-scoped pool of interned Oniguruma expressions and their per-string
/// match caches. Large grammars (JS/TS) duplicate the same ~240 expressions
/// across ~130 scanners (~3,200 slots); interning compiles each unique pattern
/// once and shares its per-string cache across all scanners in the grammar.
pub const OnigRegexPool = struct {
    allocator: Allocator,
    entries: std.ArrayList(CompiledRegex) = .empty,
    by_source: std.StringHashMapUnmanaged(RegexId) = .empty,

    pub fn init(allocator: Allocator) OnigRegexPool {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *OnigRegexPool) void {
        for (self.entries.items) |*entry| entry.deinit();
        self.entries.deinit(self.allocator);
        var keys = self.by_source.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.by_source.deinit(self.allocator);
    }

    pub fn intern(self: *OnigRegexPool, source: []const u8) !RegexId {
        if (self.by_source.get(source)) |id| return id;
        var compiled = try CompiledRegex.compile(source);
        errdefer compiled.deinit();
        const key = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(key);
        const id: RegexId = @intCast(self.entries.items.len);
        try self.entries.append(self.allocator, compiled);
        errdefer _ = self.entries.pop();
        try self.by_source.put(self.allocator, key, id);
        return id;
    }

    pub fn count(self: *const OnigRegexPool) usize {
        return self.entries.items.len;
    }
};

/// A set of Oniguruma regexes searched in parallel, mimicking
/// `vscode-oniguruma`'s `OnigScanner` (including per-string match caching).
pub const OnigScanner = struct {
    allocator: Allocator,
    storage: union(enum) {
        owned: []CompiledRegex,
        pooled: struct {
            pool: *OnigRegexPool,
            ids: []RegexId,
        },
    },

    pub fn init(allocator: Allocator, sources: []const []const u8) !*OnigScanner {
        const self = try allocator.create(OnigScanner);
        errdefer allocator.destroy(self);

        const entries = try allocator.alloc(CompiledRegex, sources.len);
        errdefer allocator.free(entries);

        var created: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < created) : (i += 1) entries[i].deinit();
        }

        for (sources, 0..) |source, i| {
            entries[i] = try CompiledRegex.compile(source);
            created += 1;
        }

        self.* = .{
            .allocator = allocator,
            .storage = .{ .owned = entries },
        };
        return self;
    }

    pub fn initPooled(allocator: Allocator, pool: *OnigRegexPool, sources: []const []const u8) !*OnigScanner {
        return initPooledCancelable(allocator, pool, sources, null);
    }

    pub fn initPooledCancelable(
        allocator: Allocator,
        pool: *OnigRegexPool,
        sources: []const []const u8,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) !*OnigScanner {
        const self = try allocator.create(OnigScanner);
        errdefer allocator.destroy(self);

        const ids = try allocator.alloc(RegexId, sources.len);
        errdefer allocator.free(ids);

        for (sources, 0..) |source, i| {
            if (cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Canceled;
            }
            ids[i] = try pool.intern(source);
        }

        self.* = .{
            .allocator = allocator,
            .storage = .{ .pooled = .{ .pool = pool, .ids = ids } },
        };
        return self;
    }

    pub fn deinit(self: *OnigScanner) void {
        switch (self.storage) {
            .owned => |entries| {
                for (entries) |*entry| entry.deinit();
                self.allocator.free(entries);
            },
            .pooled => |pooled| {
                self.allocator.free(pooled.ids);
            },
        }
        self.allocator.destroy(self);
    }

    fn regionAt(self: *const OnigScanner, index: usize) *c.OnigRegion {
        return switch (self.storage) {
            .owned => |entries| entries[index].region,
            .pooled => |pooled| pooled.pool.entries.items[pooled.ids[index]].region,
        };
    }

    inline fn matchEntry(
        entry: *CompiledRegex,
        base: [*]const u8,
        end: [*]const u8,
        utf8_start: usize,
        str_id: u64,
        options: u32,
        has_mask: bool,
        line_mask: u128,
    ) ?usize {
        // Compile-time required-ASCII prefilter: skip impossible patterns in
        // two bitwise tests before checking cache or calling libonig.
        if (has_mask) {
            if ((line_mask & entry.must_all) != entry.must_all) return null;
            if (entry.must_any != 0 and (line_mask & entry.must_any) == 0) return null;
        }

        // Mirror vscode-oniguruma's per-string match cache: for regexes
        // without `\G`, a previous search from `search_start <= utf8_start`
        // on the same string with the same options remains valid if it
        // either mismatched the rest of the string or matched at or after
        // `utf8_start` (with `region` still holding its captures).
        if (str_id != 0 and !entry.has_g_anchor and
            entry.str_id == str_id and entry.options == options and
            utf8_start >= entry.search_start)
        {
            if (!entry.matched) return null;
            if (entry.match_pos >= utf8_start) return entry.match_pos;
        }

        const status = c.onig_search(
            entry.regex,
            base,
            end,
            base + utf8_start,
            end,
            entry.region,
            options,
        );
        if (status < 0) {
            if (str_id != 0 and !entry.has_g_anchor) {
                entry.str_id = str_id;
                entry.options = options;
                entry.search_start = utf8_start;
                entry.matched = false;
            }
            return null;
        }

        const location: usize = if (entry.region.beg[0] < 0) 0 else @intCast(entry.region.beg[0]);
        if (str_id != 0 and !entry.has_g_anchor) {
            entry.str_id = str_id;
            entry.options = options;
            entry.search_start = utf8_start;
            entry.matched = true;
            entry.match_pos = location;
        }
        return location;
    }

    fn searchBestIndex(
        self: *OnigScanner,
        string: *const OnigString,
        start_position: usize,
        options: u32,
    ) ?usize {
        const utf8_start = string.utf16ToUtf8(start_position);
        const base = string.content.ptr;
        const end = base + string.content.len;
        const str_id = string.id;
        const has_mask = string.has_ascii_mask;
        const line_mask = string.ascii_mask;

        var best_index: ?usize = null;
        var best_utf8_start: usize = 0;

        switch (self.storage) {
            .owned => |entries| {
                for (entries, 0..) |*entry, regex_index| {
                    const location = matchEntry(entry, base, end, utf8_start, str_id, options, has_mask, line_mask) orelse continue;
                    if (best_index == null or location < best_utf8_start) {
                        best_index = regex_index;
                        best_utf8_start = location;
                    }
                    if (location == utf8_start) break;
                }
            },
            .pooled => |pooled| {
                const entries = pooled.pool.entries.items;
                for (pooled.ids, 0..) |id, regex_index| {
                    const entry = &entries[id];
                    const location = matchEntry(entry, base, end, utf8_start, str_id, options, has_mask, line_mask) orelse continue;
                    if (best_index == null or location < best_utf8_start) {
                        best_index = regex_index;
                        best_utf8_start = location;
                    }
                    if (location == utf8_start) break;
                }
            },
        }

        return best_index;
    }

    fn fillCaptures(region: *const c.OnigRegion, string: *const OnigString, captures: []CaptureIndex) void {
        for (captures, 0..) |*capture, i| {
            const raw_start = region.beg[i];
            const raw_end = region.end[i];
            const capture_start = if (raw_start < 0) 0 else string.utf8ToUtf16(@intCast(raw_start));
            const capture_end = if (raw_end < 0) 0 else string.utf8ToUtf16(@intCast(raw_end));
            capture.* = .{
                .start = capture_start,
                .end = capture_end,
                .length = if (capture_end >= capture_start) capture_end - capture_start else 0,
            };
        }
    }

    /// Port of `OnigScanner.findNextMatchSync`. The returned captures are in
    /// UTF-16 code units and owned by the caller.
    pub fn findNextMatchSync(
        self: *OnigScanner,
        string: *const OnigString,
        start_position: usize,
        options: u32,
    ) !?Match {
        // Each regex has its own persistent OnigRegion. Allocate and convert
        // the captures only for the winning match, like the upstream scanner.
        const index = self.searchBestIndex(string, start_position, options) orelse return null;
        const region = self.regionAt(index);
        const captures = try self.allocator.alloc(CaptureIndex, @intCast(region.num_regs));
        fillCaptures(region, string, captures);
        return .{ .index = index, .capture_indices = captures };
    }

    /// Zero-allocation variant writing captures into a caller-owned
    /// `CaptureBuffer` (stack-backed for <= 32 capture groups).
    pub fn findNextMatchSyncInto(
        self: *OnigScanner,
        string: *const OnigString,
        start_position: usize,
        options: u32,
        out_captures: *CaptureBuffer,
    ) !?usize {
        const index = self.searchBestIndex(string, start_position, options) orelse return null;
        const region = self.regionAt(index);
        const captures = try out_captures.prepare(self.allocator, @intCast(region.num_regs));
        fillCaptures(region, string, captures);
        return index;
    }
};

/// Port of `IOnigLib`.
pub const IOnigLib = struct {
    context: *anyopaque,
    vtable: *const VTable,
    allocator: Allocator,

    pub const VTable = struct {
        create_onig_scanner: *const fn (context: *anyopaque, sources: []const []const u8) anyerror!*OnigScanner,
        create_onig_string: *const fn (context: *anyopaque, content: []const u8) anyerror!*OnigString,
    };

    pub fn createOnigScanner(self: IOnigLib, sources: []const []const u8) anyerror!*OnigScanner {
        return self.vtable.create_onig_scanner(self.context, sources);
    }

    pub fn createOnigString(self: IOnigLib, content: []const u8) anyerror!*OnigString {
        return self.vtable.create_onig_string(self.context, content);
    }

    pub fn isDefaultLib(self: IOnigLib) bool {
        return self.vtable == &OnigLib.default_vtable;
    }
};

/// libonig-backed `IOnigLib`.
pub const OnigLib = struct {
    allocator: Allocator,

    pub const default_vtable = IOnigLib.VTable{
        .create_onig_scanner = createOnigScanner,
        .create_onig_string = createOnigString,
    };

    pub fn init(allocator: Allocator) OnigLib {
        return .{ .allocator = allocator };
    }

    pub fn interface(self: *OnigLib) IOnigLib {
        return .{
            .context = self,
            .allocator = self.allocator,
            .vtable = &default_vtable,
        };
    }

    fn createOnigScanner(context: *anyopaque, sources: []const []const u8) anyerror!*OnigScanner {
        const self: *OnigLib = @ptrCast(@alignCast(context));
        return OnigScanner.init(self.allocator, sources);
    }

    fn createOnigString(context: *anyopaque, content: []const u8) anyerror!*OnigString {
        const self: *OnigLib = @ptrCast(@alignCast(context));
        return OnigString.init(self.allocator, content);
    }
};

pub fn disposeOnigString(string: *OnigString) void {
    string.deinit();
}

test "onig string maps utf16 offsets" {
    var lib = OnigLib.init(std.testing.allocator);
    const onig = lib.interface();
    const text = "a😀b\u{00e9}c\n";
    const string = try onig.createOnigString(text);
    defer string.deinit();

    try std.testing.expectEqual(@as(usize, 7), string.utf16_len);
    try std.testing.expectEqualStrings("😀", string.sliceUtf16(1, 3));
    try std.testing.expectEqualStrings("bé", string.sliceUtf16(3, 5));
    try std.testing.expectEqual(@as(usize, 1), string.utf16ToUtf8(2));
    try std.testing.expectEqual(@as(usize, 3), string.utf8ToUtf16(5));
}

test "onig scanner returns utf16 captures" {
    var lib = OnigLib.init(std.testing.allocator);
    const onig = lib.interface();
    const scanner = try onig.createOnigScanner(&.{"a(b)"});
    defer scanner.deinit();
    const string = try onig.createOnigString("xxab😀");
    defer string.deinit();

    const found = (try scanner.findNextMatchSync(string, 0, FindOption.none)).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), found.index);
    try std.testing.expectEqual(@as(usize, 2), found.capture_indices[0].start);
    try std.testing.expectEqual(@as(usize, 4), found.capture_indices[0].end);
    try std.testing.expectEqual(@as(usize, 3), found.capture_indices[1].start);
    try std.testing.expectEqual(@as(usize, 4), found.capture_indices[1].end);
}

test "onig scanner supports variable-length lookbehind in the C# await rule" {
    var lib = OnigLib.init(std.testing.allocator);
    const onig = lib.interface();
    const scanner = try onig.createOnigScanner(&.{"(?<!\\.\\s*)\\b(await)\\b"});
    defer scanner.deinit();
    const string = try onig.createOnigString("obj.await; obj.  await; await foo();");
    defer string.deinit();

    const found = try scanner.findNextMatchSync(string, 0, FindOption.none) orelse return error.TestExpectedMatch;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(24, found.capture_indices[1].start);
    try std.testing.expectEqual(29, found.capture_indices[1].end);
}

test "onig scanner allocates captures only for the earliest match" {
    const allocator = std.testing.allocator;
    var lib = OnigLib.init(allocator);
    const onig = lib.interface();
    const scanner = try onig.createOnigScanner(&.{ "(z)", "(b)", "(b)" });
    defer scanner.deinit();
    const string = try onig.createOnigString("😀abz");
    defer string.deinit();
    // The first expression matches, but loses to the earlier second match.
    // The third ties and must not replace it. One allocation is sufficient.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    scanner.allocator = failing.allocator();
    defer scanner.allocator = allocator;
    const found = (try scanner.findNextMatchSync(string, 0, FindOption.none)).?;
    defer found.deinit(failing.allocator());
    try std.testing.expectEqual(@as(usize, 1), found.index);
    try std.testing.expectEqual(@as(usize, 3), found.capture_indices[1].start);
    try std.testing.expectEqual(@as(usize, 4), found.capture_indices[1].end);
}

test "onig scanner per-string cache matches uncached results including \\G and prefixUtf16" {
    const allocator = std.testing.allocator;
    var lib = OnigLib.init(allocator);
    const onig = lib.interface();
    const scanner = try onig.createOnigScanner(&.{ "never_matches", "\\Gb", "(c)", "(a)" });
    defer scanner.deinit();

    var buf: [16]u8 = undefined;
    const text = "xxaabbcc";
    @memcpy(buf[0..text.len], text);
    var string = try OnigString.initBorrowed(allocator, buf[0..text.len]);
    string.id = 42;

    var captures = CaptureBuffer{};
    defer captures.deinit(allocator);

    // At pos 0: (a) matches at 2, (c) caches at 6, never_matches caches mismatch.
    try std.testing.expectEqual(@as(?usize, 3), try scanner.findNextMatchSyncInto(&string, 0, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 2), captures.slice[0].start);

    // At pos 4: \Gb must NOT be served stale from cache and must match at 4!
    try std.testing.expectEqual(@as(?usize, 1), try scanner.findNextMatchSyncInto(&string, 4, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 4), captures.slice[0].start);

    // At pos 6: (c) hits cached match at 6 with intact capture group.
    try std.testing.expectEqual(@as(?usize, 2), try scanner.findNextMatchSyncInto(&string, 6, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 6), captures.slice[1].start);
    try std.testing.expectEqual(@as(usize, 7), captures.slice[1].end);

    // Prefix view with a distinct ID must not reuse the full line's cached match at 6.
    const prefix = string.prefixUtf16(4, 43);
    try std.testing.expectEqual(@as(?usize, null), try scanner.findNextMatchSyncInto(&prefix, 4, FindOption.none, &captures));
}

test "onig regex pool deduplicates expressions and shares per-string cache" {
    const allocator = std.testing.allocator;
    var pool = OnigRegexPool.init(allocator);
    defer pool.deinit();

    const s1 = try OnigScanner.initPooled(allocator, &pool, &.{ "\\.foo", "(bar)", "(baz)" });
    defer s1.deinit();
    const s2 = try OnigScanner.initPooled(allocator, &pool, &.{ "(baz)", "\\.foo", "(qux)" });
    defer s2.deinit();

    try std.testing.expectEqual(@as(usize, 4), pool.count());

    const text = "xx bar baz .foo qux\n";
    const str = OnigString.initBorrowedUtf8(text, 7);
    var captures = CaptureBuffer{};
    defer captures.deinit(allocator);

    try std.testing.expectEqual(@as(?usize, 1), try s1.findNextMatchSyncInto(&str, 0, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 3), captures.slice[0].start);

    // Switching to s2 reuses cached matches for (baz) and \.foo on str_id=7.
    try std.testing.expectEqual(@as(?usize, 0), try s2.findNextMatchSyncInto(&str, 7, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 7), captures.slice[0].start);
    try std.testing.expectEqual(@as(?usize, 1), try s2.findNextMatchSyncInto(&str, 11, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 11), captures.slice[0].start);
}

test "analyzeRequiredAscii is sound across crafted and corpus grammar patterns" {
    const patterns = [_][]const u8{
        "\\.on(?:click|load|change)",
        "(?i)abc",
        "(?x) foo # comment\n bar",
        "a|b",
        "a|",
        "[a-z]+",
        "[^a-z]+foo",
        "a{0,3}b",
        "a{2,3}",
        "(?=foo)bar",
        "(?!foo)bar",
        "\\d+\\.\\d+",
        "(?:[0-9]|x)y?",
        "[]a]",
        "[-a]",
        "[a-]",
        "\\p{L}+",
        "foo(?-x)bar",
        "{literal}",
        "(?<name>abc)+?",
    };
    const lines = [_][]const u8{
        "",
        " ",
        "ABC",
        "abc",
        "foobar",
        "bar",
        "b",
        "123.45",
        "9",
        "xy",
        "]",
        "-",
        "a",
        ".onclick",
        "{literal}",
        "😀éfoo",
        "const x = foo.onload(123);",
    };

    // Crafted sanity assertions
    const dot_on = analyzeRequiredAscii("\\.on(?:click|load|change)");
    try std.testing.expect((dot_on.must_all & asciiBit('.')) != 0);
    try std.testing.expect((dot_on.must_all & asciiBit('o')) != 0);
    try std.testing.expect((dot_on.must_all & asciiBit('n')) != 0);
    const ci = analyzeRequiredAscii("(?i)abc");
    try std.testing.expectEqual(@as(u128, 0), ci.must_all);
    try std.testing.expectEqual(@as(u128, 0), ci.must_any);
    const empty_alt = analyzeRequiredAscii("a|");
    try std.testing.expectEqual(@as(u128, 0), empty_alt.must_all);
    try std.testing.expectEqual(@as(u128, 0), empty_alt.must_any);

    // Differential check: whenever the prefilter skips a pattern on a line,
    // raw c.onig_search MUST return < 0 (zero false negatives).
    for (patterns) |pattern| {
        var compiled = try CompiledRegex.compile(pattern);
        defer compiled.deinit();
        for (lines) |line| {
            const str = OnigString.initBorrowedUtf8(line, 0);
            const skipped = ((str.ascii_mask & compiled.must_all) != compiled.must_all) or
                (compiled.must_any != 0 and (str.ascii_mask & compiled.must_any) == 0);
            if (skipped) {
                const status = c.onig_search(
                    compiled.regex,
                    line.ptr,
                    line.ptr + line.len,
                    line.ptr,
                    line.ptr + line.len,
                    compiled.region,
                    FindOption.none,
                );
                try std.testing.expect(status < 0);
            }
        }
    }
}
