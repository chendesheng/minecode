// Port of `vscode-json-languageservice/src/utils/strings.ts`.
//
// Includes an ECMAScript -> Oniguruma regex translation adapter so JSON Schema
// `pattern`, `patternProperties`, `format`, and glob regexes preserve JS
// semantics (`^`/`$` string anchors without `/m`, ASCII `\d`/`\w`, `\uXXXX`/
// `\u{XXXXX}` escapes, `[]`/`[^]` character classes, literal `[` inside `[...]`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const regexp = @import("../../../../../../../../../support/regexp.zig");

var onig_init_state = std.atomic.Value(u8).init(0);

pub fn ensureOnigInitialized() void {
    if (onig_init_state.load(.acquire) == 2) return;
    if (onig_init_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        regexp.initialize(null) catch {};
        onig_init_state.store(2, .release);
        return;
    }
    while (onig_init_state.load(.acquire) != 2) {
        std.atomic.spinLoopHint();
    }
}

pub fn startsWith(haystack: []const u8, needle: []const u8) bool {
    return std.mem.startsWith(u8, haystack, needle);
}

pub fn endsWith(haystack: []const u8, needle: []const u8) bool {
    return std.mem.endsWith(u8, haystack, needle);
}

pub fn convertSimple2RegExpPattern(allocator: Allocator, pattern: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (pattern) |ch| {
        switch (ch) {
            '-', '\\', '{', '}', '+', '?', '|', '^', '$', '.', ',', '[', ']', '(', ')', '#', ' ', '\t', '\r', '\n' => {
                try out.append(allocator, '\\');
                try out.append(allocator, ch);
            },
            '*' => try out.appendSlice(allocator, ".*"),
            else => try out.append(allocator, ch),
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn repeat(allocator: Allocator, value: []const u8, count: usize) ![]u8 {
    var out = try allocator.alloc(u8, value.len * count);
    var offset: usize = 0;
    for (0..count) |_| {
        @memcpy(out[offset .. offset + value.len], value);
        offset += value.len;
    }
    return out;
}

/// Counts Unicode scalar values (code points) in a UTF-8 string, matching
/// JSON Schema `minLength`/`maxLength` semantics (and upstream `stringLength`).
pub fn stringLength(str: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < str.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(str[i]) catch 1;
        i += @min(seq_len, str.len - i);
        count += 1;
    }
    return count;
}

pub const JsRegExp = struct {
    inner: regexp.RegExp,

    pub fn deinit(self: *const JsRegExp) void {
        self.inner.deinit();
    }

    pub fn testMatch(self: *const JsRegExp, input: []const u8) bool {
        return self.inner.isMatch(input);
    }
};

pub const JsRegExpFlags = struct {
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
};

/// Compiles an ECMAScript regex pattern using Oniguruma with JS compatibility
/// translation and ASCII `\d`/`\w` options.
pub fn compileJsRegExp(allocator: Allocator, pattern: []const u8, flags: JsRegExpFlags) ?JsRegExp {
    ensureOnigInitialized();
    const translated = translateJsPattern(allocator, pattern, flags) catch return null;
    defer allocator.free(translated);

    const opts = regexp.Options{
        .ignore_case = flags.ignore_case,
        .multiline = flags.dot_all,
        .digit_is_ascii = true,
        .word_is_ascii = true,
        .posix_is_ascii = true,
    };
    const re = regexp.RegExp.initWithSyntax(translated, opts, regexp.OnigSyntaxOniguruma) catch return null;
    return .{ .inner = re };
}

/// Port of `extendedRegExp` in `strings.ts`. Supports leading `(?i)` flag.
pub fn extendedRegExp(allocator: Allocator, pattern_in: []const u8) ?JsRegExp {
    var pattern = pattern_in;
    var flags = JsRegExpFlags{};
    if (std.mem.startsWith(u8, pattern, "(?i)")) {
        pattern = pattern[4..];
        flags.ignore_case = true;
    }
    return compileJsRegExp(allocator, pattern, flags);
}

/// Service-owned cache of compiled `JsRegExp` patterns to avoid recompiling
/// Oniguruma regexes on every validated string or object property.
pub const RegexCache = struct {
    allocator: Allocator,
    extended: std.StringHashMapUnmanaged(?JsRegExp) = .empty,
    formats: std.StringHashMapUnmanaged(?JsRegExp) = .empty,

    pub fn init(allocator: Allocator) RegexCache {
        return .{ .allocator = allocator };
    }

    pub fn clear(self: *RegexCache) void {
        var eit = self.extended.iterator();
        while (eit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            if (e.value_ptr.*) |re| re.deinit();
        }
        self.extended.clearRetainingCapacity();

        var fit = self.formats.iterator();
        while (fit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            if (e.value_ptr.*) |re| re.deinit();
        }
        self.formats.clearRetainingCapacity();
    }

    pub fn deinit(self: *RegexCache) void {
        self.clear();
        self.extended.deinit(self.allocator);
        self.formats.deinit(self.allocator);
    }

    pub fn getExtended(self: *RegexCache, pattern: []const u8) ?*const JsRegExp {
        if (self.extended.getPtr(pattern)) |slot| {
            return if (slot.*) |*re| re else null;
        }
        const key_copy = self.allocator.dupe(u8, pattern) catch return null;
        const compiled = extendedRegExp(self.allocator, pattern);
        self.extended.put(self.allocator, key_copy, compiled) catch {
            self.allocator.free(key_copy);
            if (compiled) |re| re.deinit();
            return null;
        };
        const slot = self.extended.getPtr(key_copy).?;
        return if (slot.*) |*re| re else null;
    }

    pub fn getFormat(self: *RegexCache, name: []const u8, pattern: []const u8, flags: JsRegExpFlags) ?*const JsRegExp {
        if (self.formats.getPtr(name)) |slot| {
            return if (slot.*) |*re| re else null;
        }
        const key_copy = self.allocator.dupe(u8, name) catch return null;
        const compiled = compileJsRegExp(self.allocator, pattern, flags);
        self.formats.put(self.allocator, key_copy, compiled) catch {
            self.allocator.free(key_copy);
            if (compiled) |re| re.deinit();
            return null;
        };
        const slot = self.formats.getPtr(key_copy).?;
        return if (slot.*) |*re| re else null;
    }
};

/// Translates an ECMAScript regular expression pattern to Oniguruma syntax:
/// - Unescaped `^` outside `[...]` -> `\A` (when `!multiline`)
/// - Unescaped `$` outside `[...]` -> `\z` (when `!multiline`)
/// - Unescaped `.` outside `[...]` -> `[^\n\r\x{2028}\x{2029}]` (when `!dot_all`)
/// - `\u{HEX}` -> `\x{HEX}`, `\uXXXX` (including surrogate pairs) -> `\x{CP}`
/// - `\cA`..`\cZ` -> `\x01`..`\x1A`
/// - Empty character class `[]` -> `(?!)` and `[^]` -> `(?m:.)`
/// - Unescaped `[` inside `[...]` -> `\[` (JS has no POSIX classes or intersection)
/// - Unescaped `-` at start/end of `[...]` preserved cleanly
pub fn translateJsPattern(allocator: Allocator, pattern: []const u8, flags: JsRegExpFlags) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var in_class = false;
    var class_start_out_len: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) {
        const ch = pattern[i];
        if (ch == '\\') {
            if (i + 1 >= pattern.len) {
                try out.append(allocator, '\\');
                break;
            }
            const next = pattern[i + 1];
            switch (next) {
                'u' => {
                    if (i + 2 < pattern.len and pattern[i + 2] == '{') {
                        if (std.mem.indexOfScalarPos(u8, pattern, i + 3, '}')) |close| {
                            try out.appendSlice(allocator, "\\x{");
                            try out.appendSlice(allocator, pattern[i + 3 .. close]);
                            try out.append(allocator, '}');
                            i = close + 1;
                            continue;
                        }
                    } else if (i + 6 <= pattern.len) {
                        if (parseHex4(pattern[i + 2 .. i + 6])) |hi| {
                            // Check for surrogate pair `\uD800..\uDBFF\uDC00..\uDFFF`
                            if (hi >= 0xD800 and hi <= 0xDBFF and i + 12 <= pattern.len and pattern[i + 6] == '\\' and pattern[i + 7] == 'u') {
                                if (parseHex4(pattern[i + 8 .. i + 12])) |lo| {
                                    if (lo >= 0xDC00 and lo <= 0xDFFF) {
                                        const cp: u32 = 0x10000 + ((@as(u32, hi - 0xD800) << 10) | @as(u32, lo - 0xDC00));
                                        var buf: [16]u8 = undefined;
                                        const s = std.fmt.bufPrint(&buf, "\\x{{{x}}}", .{cp}) catch unreachable;
                                        try out.appendSlice(allocator, s);
                                        i += 12;
                                        continue;
                                    }
                                }
                            }
                            var buf: [16]u8 = undefined;
                            const s = std.fmt.bufPrint(&buf, "\\x{{{x}}}", .{hi}) catch unreachable;
                            try out.appendSlice(allocator, s);
                            i += 6;
                            continue;
                        }
                    }
                    try out.appendSlice(allocator, pattern[i .. i + 2]);
                    i += 2;
                    continue;
                },
                'c' => {
                    if (i + 2 < pattern.len and std.ascii.isAlphabetic(pattern[i + 2])) {
                        const ctrl: u8 = pattern[i + 2] & 0x1F;
                        var buf: [8]u8 = undefined;
                        const s = std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{ctrl}) catch unreachable;
                        try out.appendSlice(allocator, s);
                        i += 3;
                        continue;
                    }
                    try out.appendSlice(allocator, pattern[i .. i + 2]);
                    i += 2;
                    continue;
                },
                '0' => {
                    // JS `\0` (when not followed by digit) is NUL byte `\x00`.
                    if (i + 2 >= pattern.len or !std.ascii.isDigit(pattern[i + 2])) {
                        try out.appendSlice(allocator, "\\x00");
                        i += 2;
                        continue;
                    }
                    try out.appendSlice(allocator, pattern[i .. i + 2]);
                    i += 2;
                    continue;
                },
                'v' => {
                    // JS `\v` is vertical tab U+000B, not Oniguruma vertical whitespace.
                    try out.appendSlice(allocator, "\\x0b");
                    i += 2;
                    continue;
                },
                else => {
                    try out.appendSlice(allocator, pattern[i .. i + 2]);
                    i += 2;
                    continue;
                },
            }
        }

        if (in_class) {
            if (ch == ']') {
                in_class = false;
                const inner = out.items[class_start_out_len..];
                if (inner.len == 1 and inner[0] == '[') {
                    // Empty class `[]` -> never matches
                    out.shrinkRetainingCapacity(class_start_out_len);
                    try out.appendSlice(allocator, "(?!)");
                } else if (inner.len == 2 and inner[0] == '[' and inner[1] == '^') {
                    // Negated empty class `[^]` -> matches any character including newlines
                    out.shrinkRetainingCapacity(class_start_out_len);
                    try out.appendSlice(allocator, "(?m:.)");
                } else {
                    try out.append(allocator, ']');
                }
                i += 1;
                continue;
            }
            if (ch == '[') {
                // In JS, `[` inside `[...]` is a literal `[`, not character class intersection.
                try out.appendSlice(allocator, "\\[");
                i += 1;
                continue;
            }
            // In JS, `&&` inside `[...]` is literal `&` (not Oniguruma class intersection).
            if (ch == '&' and i + 1 < pattern.len and pattern[i + 1] == '&') {
                try out.appendSlice(allocator, "\\&\\&");
                i += 2;
                continue;
            }
            try out.append(allocator, ch);
            i += 1;
            continue;
        }

        switch (ch) {
            '[' => {
                in_class = true;
                class_start_out_len = out.items.len;
                try out.append(allocator, '[');
                i += 1;
            },
            '^' => {
                if (flags.multiline) {
                    try out.append(allocator, '^');
                } else {
                    try out.appendSlice(allocator, "\\A");
                }
                i += 1;
            },
            '$' => {
                if (flags.multiline) {
                    try out.append(allocator, '$');
                } else {
                    try out.appendSlice(allocator, "\\z");
                }
                i += 1;
            },
            '.' => {
                if (flags.dot_all) {
                    try out.append(allocator, '.');
                } else {
                    try out.appendSlice(allocator, "[^\\n\\r\\x{2028}\\x{2029}]");
                }
                i += 1;
            },
            else => {
                try out.append(allocator, ch);
                i += 1;
            },
        }
    }

    return out.toOwnedSlice(allocator);
}

fn parseHex4(s: []const u8) ?u16 {
    if (s.len != 4) return null;
    var val: u16 = 0;
    for (s) |c| {
        const d: u16 = if (c >= '0' and c <= '9')
            c - '0'
        else if (c >= 'a' and c <= 'f')
            c - 'a' + 10
        else if (c >= 'A' and c <= 'F')
            c - 'A' + 10
        else
            return null;
        val = (val << 4) | d;
    }
    return val;
}
