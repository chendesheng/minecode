//! GitHub-style heading slugs, a port of
//! `vscode/extensions/markdown-language-features/src/slugify.ts`.
//!
//! Upstream slugification is
//! `heading.trim().toLowerCase().replace(githubSlugReplaceRegex, '').replace(/\s/g, '-')`.
//! The generated `githubSlugReplaceRegex` removes a large fixed set of
//! punctuation, symbol and emoji code points. The removal ranges below are a
//! one-time committed translation of that regex (including its UTF-16
//! surrogate-pair alternatives) into Unicode scalar ranges, so there is no
//! runtime table generation. The Unicode lowercase table is likewise committed
//! and covers every one-to-one simple lowercase mapping plus U+0130's
//! two-code-point mapping.
//!
//! Adaptation: JavaScript's `String.prototype.toLowerCase` applies
//! context-sensitive final-sigma handling to a whole string; the committed
//! table applies context-free simple mappings. No test depends on final-sigma
//! context.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Stateful slug builder for one document. Duplicate headings get `-1`, `-2`,
/// exactly like `githubSlugifier.createBuilder()`.
pub const SlugBuilder = struct {
    allocator: Allocator,
    counts: std.StringHashMap(usize),

    pub fn init(allocator: Allocator) SlugBuilder {
        return .{
            .allocator = allocator,
            .counts = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *SlugBuilder) void {
        var keys = self.counts.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.counts.deinit();
    }

    pub fn add(self: *SlugBuilder, heading: []const u8) ![]const u8 {
        const base = try slugify(self.allocator, heading);
        errdefer self.allocator.free(base);
        const entry = try self.counts.getOrPut(base);
        if (!entry.found_existing) {
            entry.value_ptr.* = 0;
            const key = self.allocator.dupe(u8, base) catch |err| {
                _ = self.counts.remove(base);
                return err;
            };
            entry.key_ptr.* = key;
            return base;
        }
        entry.value_ptr.* += 1;
        const suffixed = try std.fmt.allocPrint(self.allocator, "{s}-{d}", .{ base, entry.value_ptr.* });
        self.allocator.free(base);
        return suffixed;
    }
};

/// Converts a heading's plain text to the fragment used by `#heading` links.
pub fn slugify(allocator: Allocator, heading: []const u8) ![]const u8 {
    const trimmed = trimJsWhitespace(heading);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var offset: usize = 0;
    while (offset < trimmed.len) {
        const decoded = decodeAt(trimmed, offset);
        if (decoded.len == 0) break;
        offset += decoded.len;

        var cps: [2]u21 = .{ decoded.cp, 0 };
        var count: usize = 1;
        if (decoded.cp == 0x130) {
            // İ lowercases to `i` + COMBINING DOT ABOVE.
            cps = .{ 'i', 0x307 };
            count = 2;
        } else if (lowercaseCodepoint(decoded.cp)) |lower| {
            cps[0] = lower;
        }

        for (cps[0..count]) |cp| {
            if (removedCodepoint(cp)) continue;
            if (isJsWhitespaceCodepoint(cp)) {
                try out.append(allocator, '-');
                continue;
            }
            try appendCodepoint(allocator, &out, cp);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Lowercase `text` without applying the GitHub punctuation/emoji removal.
/// Used by `fromFragment` (`normalizeFragment`) and the table-of-contents
/// lookup equality.
pub fn lowercase(allocator: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = decodeAt(text, offset);
        if (decoded.len == 0) break;
        offset += decoded.len;
        try appendLowered(allocator, &out, decoded.cp);
    }
    return out.toOwnedSlice(allocator);
}

/// Normalizes a link fragment (`#Usage` -> `usage`) for lookup.
pub fn normalizeFragment(allocator: Allocator, fragment: []const u8) ![]const u8 {
    const value = if (fragment.len > 0 and fragment[0] == '#') fragment[1..] else fragment;
    return lowercase(allocator, value);
}

/// `GithubSlug.equals`: both values are lowercased before comparison.
pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    var a_iter = LoweredIter{ .text = a };
    var b_iter = LoweredIter{ .text = b };
    while (true) {
        const lc = a_iter.next();
        const rc = b_iter.next();
        if (lc != rc) return false;
        if (lc == null) return true;
    }
}

const LoweredIter = struct {
    text: []const u8,
    offset: usize = 0,
    pending: [2]u21 = .{ 0, 0 },
    pending_index: usize = 0,
    pending_count: usize = 0,

    fn next(self: *LoweredIter) ?u21 {
        if (self.pending_index < self.pending_count) {
            const cp = self.pending[self.pending_index];
            self.pending_index += 1;
            return cp;
        }
        if (self.offset >= self.text.len) return null;
        const lowered = lowerAt(self.text, self.offset);
        if (lowered.len == 0 or lowered.count == 0) return null;
        self.offset += lowered.len;
        self.pending = lowered.cps;
        self.pending_count = lowered.count;
        self.pending_index = 1;
        return self.pending[0];
    }
};

fn appendLowered(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    if (cp == 0x130) {
        try out.append(list_allocator, 'i');
        try appendCodepoint(list_allocator, out, 0x307);
        return;
    }
    try appendCodepoint(list_allocator, out, lowercaseCodepoint(cp) orelse cp);
}

fn appendCodepoint(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(cp, &buffer) catch return;
    try out.appendSlice(list_allocator, buffer[0..length]);
}

const Decoded = struct { cp: u21, len: usize };

fn decodeAt(text: []const u8, offset: usize) Decoded {
    if (offset >= text.len) return .{ .cp = 0, .len = 0 };
    const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (offset + len > text.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(text[offset .. offset + len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = len };
}

const Lowered = struct { cps: [2]u21 = .{ 0, 0 }, count: usize = 0, len: usize = 0 };

fn lowerAt(text: []const u8, offset: usize) Lowered {
    const decoded = decodeAt(text, offset);
    if (decoded.len == 0) return .{};
    if (decoded.cp == 0x130) {
        return .{ .cps = .{ 'i', 0x307 }, .count = 2, .len = decoded.len };
    }
    return .{
        .cps = .{ lowercaseCodepoint(decoded.cp) orelse decoded.cp, 0 },
        .count = 1,
        .len = decoded.len,
    };
}

fn trimJsWhitespace(text: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = 0;
    var has_content = false;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = decodeAt(text, offset);
        if (decoded.len == 0) break;
        const next = offset + decoded.len;
        if (!isJsWhitespaceCodepoint(decoded.cp)) {
            if (!has_content) {
                start = offset;
                has_content = true;
            }
            end = next;
        }
        offset = next;
    }
    return text[start..end];
}

fn isJsWhitespaceCodepoint(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

fn removedCodepoint(cp: u21) bool {
    var low: usize = 0;
    var high: usize = removed_codepoint_ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const range = removed_codepoint_ranges[mid];
        if (cp < range.start) {
            high = mid;
        } else if (cp > range.end) {
            low = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn lowercaseCodepoint(cp: u21) ?u21 {
    var low: usize = 0;
    var high: usize = lowercase_ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const range = lowercase_ranges[mid];
        if (cp < range.start) {
            high = mid;
        } else if (cp > range.end) {
            low = mid + 1;
        } else {
            const value = @as(i32, @intCast(cp)) + range.delta;
            if (value < 0 or value > 0x10FFFF) return null;
            return @intCast(value);
        }
    }
    return null;
}

const CodepointRange = struct { start: u21, end: u21 };
const LowercaseRange = struct { start: u21, end: u21, delta: i32 };

const removed_codepoint_ranges = [_]CodepointRange{
    .{ .start = 0x0, .end = 0x1F },         .{ .start = 0x21, .end = 0x2C },       .{ .start = 0x2E, .end = 0x2F },
    .{ .start = 0x3A, .end = 0x40 },        .{ .start = 0x5B, .end = 0x5E },       .{ .start = 0x60, .end = 0x60 },
    .{ .start = 0x7B, .end = 0xA9 },        .{ .start = 0xAB, .end = 0xB4 },       .{ .start = 0xB6, .end = 0xB9 },
    .{ .start = 0xBB, .end = 0xBF },        .{ .start = 0xD7, .end = 0xD7 },       .{ .start = 0xF7, .end = 0xF7 },
    .{ .start = 0x2C2, .end = 0x2C5 },      .{ .start = 0x2D2, .end = 0x2DF },     .{ .start = 0x2E5, .end = 0x2EB },
    .{ .start = 0x2ED, .end = 0x2ED },      .{ .start = 0x2EF, .end = 0x2FF },     .{ .start = 0x375, .end = 0x375 },
    .{ .start = 0x378, .end = 0x379 },      .{ .start = 0x37E, .end = 0x37E },     .{ .start = 0x380, .end = 0x385 },
    .{ .start = 0x387, .end = 0x387 },      .{ .start = 0x38B, .end = 0x38B },     .{ .start = 0x38D, .end = 0x38D },
    .{ .start = 0x3A2, .end = 0x3A2 },      .{ .start = 0x3F6, .end = 0x3F6 },     .{ .start = 0x482, .end = 0x482 },
    .{ .start = 0x530, .end = 0x530 },      .{ .start = 0x557, .end = 0x558 },     .{ .start = 0x55A, .end = 0x55F },
    .{ .start = 0x589, .end = 0x590 },      .{ .start = 0x5BE, .end = 0x5BE },     .{ .start = 0x5C0, .end = 0x5C0 },
    .{ .start = 0x5C3, .end = 0x5C3 },      .{ .start = 0x5C6, .end = 0x5C6 },     .{ .start = 0x5C8, .end = 0x5CF },
    .{ .start = 0x5EB, .end = 0x5EE },      .{ .start = 0x5F3, .end = 0x60F },     .{ .start = 0x61B, .end = 0x61F },
    .{ .start = 0x66A, .end = 0x66D },      .{ .start = 0x6D4, .end = 0x6D4 },     .{ .start = 0x6DD, .end = 0x6DE },
    .{ .start = 0x6E9, .end = 0x6E9 },      .{ .start = 0x6FD, .end = 0x6FE },     .{ .start = 0x700, .end = 0x70F },
    .{ .start = 0x74B, .end = 0x74C },      .{ .start = 0x7B2, .end = 0x7BF },     .{ .start = 0x7F6, .end = 0x7F9 },
    .{ .start = 0x7FB, .end = 0x7FC },      .{ .start = 0x7FE, .end = 0x7FF },     .{ .start = 0x82E, .end = 0x83F },
    .{ .start = 0x85C, .end = 0x85F },      .{ .start = 0x86B, .end = 0x89F },     .{ .start = 0x8B5, .end = 0x8B5 },
    .{ .start = 0x8C8, .end = 0x8D2 },      .{ .start = 0x8E2, .end = 0x8E2 },     .{ .start = 0x964, .end = 0x965 },
    .{ .start = 0x970, .end = 0x970 },      .{ .start = 0x984, .end = 0x984 },     .{ .start = 0x98D, .end = 0x98E },
    .{ .start = 0x991, .end = 0x992 },      .{ .start = 0x9A9, .end = 0x9A9 },     .{ .start = 0x9B1, .end = 0x9B1 },
    .{ .start = 0x9B3, .end = 0x9B5 },      .{ .start = 0x9BA, .end = 0x9BB },     .{ .start = 0x9C5, .end = 0x9C6 },
    .{ .start = 0x9C9, .end = 0x9CA },      .{ .start = 0x9CF, .end = 0x9D6 },     .{ .start = 0x9D8, .end = 0x9DB },
    .{ .start = 0x9DE, .end = 0x9DE },      .{ .start = 0x9E4, .end = 0x9E5 },     .{ .start = 0x9F2, .end = 0x9FB },
    .{ .start = 0x9FD, .end = 0x9FD },      .{ .start = 0x9FF, .end = 0xA00 },     .{ .start = 0xA04, .end = 0xA04 },
    .{ .start = 0xA0B, .end = 0xA0E },      .{ .start = 0xA11, .end = 0xA12 },     .{ .start = 0xA29, .end = 0xA29 },
    .{ .start = 0xA31, .end = 0xA31 },      .{ .start = 0xA34, .end = 0xA34 },     .{ .start = 0xA37, .end = 0xA37 },
    .{ .start = 0xA3A, .end = 0xA3B },      .{ .start = 0xA3D, .end = 0xA3D },     .{ .start = 0xA43, .end = 0xA46 },
    .{ .start = 0xA49, .end = 0xA4A },      .{ .start = 0xA4E, .end = 0xA50 },     .{ .start = 0xA52, .end = 0xA58 },
    .{ .start = 0xA5D, .end = 0xA5D },      .{ .start = 0xA5F, .end = 0xA65 },     .{ .start = 0xA76, .end = 0xA80 },
    .{ .start = 0xA84, .end = 0xA84 },      .{ .start = 0xA8E, .end = 0xA8E },     .{ .start = 0xA92, .end = 0xA92 },
    .{ .start = 0xAA9, .end = 0xAA9 },      .{ .start = 0xAB1, .end = 0xAB1 },     .{ .start = 0xAB4, .end = 0xAB4 },
    .{ .start = 0xABA, .end = 0xABB },      .{ .start = 0xAC6, .end = 0xAC6 },     .{ .start = 0xACA, .end = 0xACA },
    .{ .start = 0xACE, .end = 0xACF },      .{ .start = 0xAD1, .end = 0xADF },     .{ .start = 0xAE4, .end = 0xAE5 },
    .{ .start = 0xAF0, .end = 0xAF8 },      .{ .start = 0xB00, .end = 0xB00 },     .{ .start = 0xB04, .end = 0xB04 },
    .{ .start = 0xB0D, .end = 0xB0E },      .{ .start = 0xB11, .end = 0xB12 },     .{ .start = 0xB29, .end = 0xB29 },
    .{ .start = 0xB31, .end = 0xB31 },      .{ .start = 0xB34, .end = 0xB34 },     .{ .start = 0xB3A, .end = 0xB3B },
    .{ .start = 0xB45, .end = 0xB46 },      .{ .start = 0xB49, .end = 0xB4A },     .{ .start = 0xB4E, .end = 0xB54 },
    .{ .start = 0xB58, .end = 0xB5B },      .{ .start = 0xB5E, .end = 0xB5E },     .{ .start = 0xB64, .end = 0xB65 },
    .{ .start = 0xB70, .end = 0xB70 },      .{ .start = 0xB72, .end = 0xB81 },     .{ .start = 0xB84, .end = 0xB84 },
    .{ .start = 0xB8B, .end = 0xB8D },      .{ .start = 0xB91, .end = 0xB91 },     .{ .start = 0xB96, .end = 0xB98 },
    .{ .start = 0xB9B, .end = 0xB9B },      .{ .start = 0xB9D, .end = 0xB9D },     .{ .start = 0xBA0, .end = 0xBA2 },
    .{ .start = 0xBA5, .end = 0xBA7 },      .{ .start = 0xBAB, .end = 0xBAD },     .{ .start = 0xBBA, .end = 0xBBD },
    .{ .start = 0xBC3, .end = 0xBC5 },      .{ .start = 0xBC9, .end = 0xBC9 },     .{ .start = 0xBCE, .end = 0xBCF },
    .{ .start = 0xBD1, .end = 0xBD6 },      .{ .start = 0xBD8, .end = 0xBE5 },     .{ .start = 0xBF0, .end = 0xBFF },
    .{ .start = 0xC0D, .end = 0xC0D },      .{ .start = 0xC11, .end = 0xC11 },     .{ .start = 0xC29, .end = 0xC29 },
    .{ .start = 0xC3A, .end = 0xC3C },      .{ .start = 0xC45, .end = 0xC45 },     .{ .start = 0xC49, .end = 0xC49 },
    .{ .start = 0xC4E, .end = 0xC54 },      .{ .start = 0xC57, .end = 0xC57 },     .{ .start = 0xC5B, .end = 0xC5F },
    .{ .start = 0xC64, .end = 0xC65 },      .{ .start = 0xC70, .end = 0xC7F },     .{ .start = 0xC84, .end = 0xC84 },
    .{ .start = 0xC8D, .end = 0xC8D },      .{ .start = 0xC91, .end = 0xC91 },     .{ .start = 0xCA9, .end = 0xCA9 },
    .{ .start = 0xCB4, .end = 0xCB4 },      .{ .start = 0xCBA, .end = 0xCBB },     .{ .start = 0xCC5, .end = 0xCC5 },
    .{ .start = 0xCC9, .end = 0xCC9 },      .{ .start = 0xCCE, .end = 0xCD4 },     .{ .start = 0xCD7, .end = 0xCDD },
    .{ .start = 0xCDF, .end = 0xCDF },      .{ .start = 0xCE4, .end = 0xCE5 },     .{ .start = 0xCF0, .end = 0xCF0 },
    .{ .start = 0xCF3, .end = 0xCFF },      .{ .start = 0xD0D, .end = 0xD0D },     .{ .start = 0xD11, .end = 0xD11 },
    .{ .start = 0xD45, .end = 0xD45 },      .{ .start = 0xD49, .end = 0xD49 },     .{ .start = 0xD4F, .end = 0xD53 },
    .{ .start = 0xD58, .end = 0xD5E },      .{ .start = 0xD64, .end = 0xD65 },     .{ .start = 0xD70, .end = 0xD79 },
    .{ .start = 0xD80, .end = 0xD80 },      .{ .start = 0xD84, .end = 0xD84 },     .{ .start = 0xD97, .end = 0xD99 },
    .{ .start = 0xDB2, .end = 0xDB2 },      .{ .start = 0xDBC, .end = 0xDBC },     .{ .start = 0xDBE, .end = 0xDBF },
    .{ .start = 0xDC7, .end = 0xDC9 },      .{ .start = 0xDCB, .end = 0xDCE },     .{ .start = 0xDD5, .end = 0xDD5 },
    .{ .start = 0xDD7, .end = 0xDD7 },      .{ .start = 0xDE0, .end = 0xDE5 },     .{ .start = 0xDF0, .end = 0xDF1 },
    .{ .start = 0xDF4, .end = 0xE00 },      .{ .start = 0xE3B, .end = 0xE3F },     .{ .start = 0xE4F, .end = 0xE4F },
    .{ .start = 0xE5A, .end = 0xE80 },      .{ .start = 0xE83, .end = 0xE83 },     .{ .start = 0xE85, .end = 0xE85 },
    .{ .start = 0xE8B, .end = 0xE8B },      .{ .start = 0xEA4, .end = 0xEA4 },     .{ .start = 0xEA6, .end = 0xEA6 },
    .{ .start = 0xEBE, .end = 0xEBF },      .{ .start = 0xEC5, .end = 0xEC5 },     .{ .start = 0xEC7, .end = 0xEC7 },
    .{ .start = 0xECE, .end = 0xECF },      .{ .start = 0xEDA, .end = 0xEDB },     .{ .start = 0xEE0, .end = 0xEFF },
    .{ .start = 0xF01, .end = 0xF17 },      .{ .start = 0xF1A, .end = 0xF1F },     .{ .start = 0xF2A, .end = 0xF34 },
    .{ .start = 0xF36, .end = 0xF36 },      .{ .start = 0xF38, .end = 0xF38 },     .{ .start = 0xF3A, .end = 0xF3D },
    .{ .start = 0xF48, .end = 0xF48 },      .{ .start = 0xF6D, .end = 0xF70 },     .{ .start = 0xF85, .end = 0xF85 },
    .{ .start = 0xF98, .end = 0xF98 },      .{ .start = 0xFBD, .end = 0xFC5 },     .{ .start = 0xFC7, .end = 0xFFF },
    .{ .start = 0x104A, .end = 0x104F },    .{ .start = 0x109E, .end = 0x109F },   .{ .start = 0x10C6, .end = 0x10C6 },
    .{ .start = 0x10C8, .end = 0x10CC },    .{ .start = 0x10CE, .end = 0x10CF },   .{ .start = 0x10FB, .end = 0x10FB },
    .{ .start = 0x1249, .end = 0x1249 },    .{ .start = 0x124E, .end = 0x124F },   .{ .start = 0x1257, .end = 0x1257 },
    .{ .start = 0x1259, .end = 0x1259 },    .{ .start = 0x125E, .end = 0x125F },   .{ .start = 0x1289, .end = 0x1289 },
    .{ .start = 0x128E, .end = 0x128F },    .{ .start = 0x12B1, .end = 0x12B1 },   .{ .start = 0x12B6, .end = 0x12B7 },
    .{ .start = 0x12BF, .end = 0x12BF },    .{ .start = 0x12C1, .end = 0x12C1 },   .{ .start = 0x12C6, .end = 0x12C7 },
    .{ .start = 0x12D7, .end = 0x12D7 },    .{ .start = 0x1311, .end = 0x1311 },   .{ .start = 0x1316, .end = 0x1317 },
    .{ .start = 0x135B, .end = 0x135C },    .{ .start = 0x1360, .end = 0x137F },   .{ .start = 0x1390, .end = 0x139F },
    .{ .start = 0x13F6, .end = 0x13F7 },    .{ .start = 0x13FE, .end = 0x1400 },   .{ .start = 0x166D, .end = 0x166E },
    .{ .start = 0x1680, .end = 0x1680 },    .{ .start = 0x169B, .end = 0x169F },   .{ .start = 0x16EB, .end = 0x16ED },
    .{ .start = 0x16F9, .end = 0x16FF },    .{ .start = 0x170D, .end = 0x170D },   .{ .start = 0x1715, .end = 0x171F },
    .{ .start = 0x1735, .end = 0x173F },    .{ .start = 0x1754, .end = 0x175F },   .{ .start = 0x176D, .end = 0x176D },
    .{ .start = 0x1771, .end = 0x1771 },    .{ .start = 0x1774, .end = 0x177F },   .{ .start = 0x17D4, .end = 0x17D6 },
    .{ .start = 0x17D8, .end = 0x17DB },    .{ .start = 0x17DE, .end = 0x17DF },   .{ .start = 0x17EA, .end = 0x180A },
    .{ .start = 0x180E, .end = 0x180F },    .{ .start = 0x181A, .end = 0x181F },   .{ .start = 0x1879, .end = 0x187F },
    .{ .start = 0x18AB, .end = 0x18AF },    .{ .start = 0x18F6, .end = 0x18FF },   .{ .start = 0x191F, .end = 0x191F },
    .{ .start = 0x192C, .end = 0x192F },    .{ .start = 0x193C, .end = 0x1945 },   .{ .start = 0x196E, .end = 0x196F },
    .{ .start = 0x1975, .end = 0x197F },    .{ .start = 0x19AC, .end = 0x19AF },   .{ .start = 0x19CA, .end = 0x19CF },
    .{ .start = 0x19DA, .end = 0x19FF },    .{ .start = 0x1A1C, .end = 0x1A1F },   .{ .start = 0x1A5F, .end = 0x1A5F },
    .{ .start = 0x1A7D, .end = 0x1A7E },    .{ .start = 0x1A8A, .end = 0x1A8F },   .{ .start = 0x1A9A, .end = 0x1AA6 },
    .{ .start = 0x1AA8, .end = 0x1AAF },    .{ .start = 0x1AC1, .end = 0x1AFF },   .{ .start = 0x1B4C, .end = 0x1B4F },
    .{ .start = 0x1B5A, .end = 0x1B6A },    .{ .start = 0x1B74, .end = 0x1B7F },   .{ .start = 0x1BF4, .end = 0x1BFF },
    .{ .start = 0x1C38, .end = 0x1C3F },    .{ .start = 0x1C4A, .end = 0x1C4C },   .{ .start = 0x1C7E, .end = 0x1C7F },
    .{ .start = 0x1C89, .end = 0x1C8F },    .{ .start = 0x1CBB, .end = 0x1CBC },   .{ .start = 0x1CC0, .end = 0x1CCF },
    .{ .start = 0x1CD3, .end = 0x1CD3 },    .{ .start = 0x1CFB, .end = 0x1CFF },   .{ .start = 0x1DFA, .end = 0x1DFA },
    .{ .start = 0x1F16, .end = 0x1F17 },    .{ .start = 0x1F1E, .end = 0x1F1F },   .{ .start = 0x1F46, .end = 0x1F47 },
    .{ .start = 0x1F4E, .end = 0x1F4F },    .{ .start = 0x1F58, .end = 0x1F58 },   .{ .start = 0x1F5A, .end = 0x1F5A },
    .{ .start = 0x1F5C, .end = 0x1F5C },    .{ .start = 0x1F5E, .end = 0x1F5E },   .{ .start = 0x1F7E, .end = 0x1F7F },
    .{ .start = 0x1FB5, .end = 0x1FB5 },    .{ .start = 0x1FBD, .end = 0x1FBD },   .{ .start = 0x1FBF, .end = 0x1FC1 },
    .{ .start = 0x1FC5, .end = 0x1FC5 },    .{ .start = 0x1FCD, .end = 0x1FCF },   .{ .start = 0x1FD4, .end = 0x1FD5 },
    .{ .start = 0x1FDC, .end = 0x1FDF },    .{ .start = 0x1FED, .end = 0x1FF1 },   .{ .start = 0x1FF5, .end = 0x1FF5 },
    .{ .start = 0x1FFD, .end = 0x203E },    .{ .start = 0x2041, .end = 0x2053 },   .{ .start = 0x2055, .end = 0x2070 },
    .{ .start = 0x2072, .end = 0x207E },    .{ .start = 0x2080, .end = 0x208F },   .{ .start = 0x209D, .end = 0x20CF },
    .{ .start = 0x20F1, .end = 0x2101 },    .{ .start = 0x2103, .end = 0x2106 },   .{ .start = 0x2108, .end = 0x2109 },
    .{ .start = 0x2114, .end = 0x2114 },    .{ .start = 0x2116, .end = 0x2118 },   .{ .start = 0x211E, .end = 0x2123 },
    .{ .start = 0x2125, .end = 0x2125 },    .{ .start = 0x2127, .end = 0x2127 },   .{ .start = 0x2129, .end = 0x2129 },
    .{ .start = 0x212E, .end = 0x212E },    .{ .start = 0x213A, .end = 0x213B },   .{ .start = 0x2140, .end = 0x2144 },
    .{ .start = 0x214A, .end = 0x214D },    .{ .start = 0x214F, .end = 0x215F },   .{ .start = 0x2189, .end = 0x24B5 },
    .{ .start = 0x24EA, .end = 0x2BFF },    .{ .start = 0x2C2F, .end = 0x2C2F },   .{ .start = 0x2C5F, .end = 0x2C5F },
    .{ .start = 0x2CE5, .end = 0x2CEA },    .{ .start = 0x2CF4, .end = 0x2CFF },   .{ .start = 0x2D26, .end = 0x2D26 },
    .{ .start = 0x2D28, .end = 0x2D2C },    .{ .start = 0x2D2E, .end = 0x2D2F },   .{ .start = 0x2D68, .end = 0x2D6E },
    .{ .start = 0x2D70, .end = 0x2D7E },    .{ .start = 0x2D97, .end = 0x2D9F },   .{ .start = 0x2DA7, .end = 0x2DA7 },
    .{ .start = 0x2DAF, .end = 0x2DAF },    .{ .start = 0x2DB7, .end = 0x2DB7 },   .{ .start = 0x2DBF, .end = 0x2DBF },
    .{ .start = 0x2DC7, .end = 0x2DC7 },    .{ .start = 0x2DCF, .end = 0x2DCF },   .{ .start = 0x2DD7, .end = 0x2DD7 },
    .{ .start = 0x2DDF, .end = 0x2DDF },    .{ .start = 0x2E00, .end = 0x2E2E },   .{ .start = 0x2E30, .end = 0x3004 },
    .{ .start = 0x3008, .end = 0x3020 },    .{ .start = 0x3030, .end = 0x3030 },   .{ .start = 0x3036, .end = 0x3037 },
    .{ .start = 0x303D, .end = 0x3040 },    .{ .start = 0x3097, .end = 0x3098 },   .{ .start = 0x309B, .end = 0x309C },
    .{ .start = 0x30A0, .end = 0x30A0 },    .{ .start = 0x30FB, .end = 0x30FB },   .{ .start = 0x3100, .end = 0x3104 },
    .{ .start = 0x3130, .end = 0x3130 },    .{ .start = 0x318F, .end = 0x319F },   .{ .start = 0x31C0, .end = 0x31EF },
    .{ .start = 0x3200, .end = 0x33FF },    .{ .start = 0x4DC0, .end = 0x4DFF },   .{ .start = 0x9FFD, .end = 0x9FFF },
    .{ .start = 0xA48D, .end = 0xA4CF },    .{ .start = 0xA4FE, .end = 0xA4FF },   .{ .start = 0xA60D, .end = 0xA60F },
    .{ .start = 0xA62C, .end = 0xA63F },    .{ .start = 0xA673, .end = 0xA673 },   .{ .start = 0xA67E, .end = 0xA67E },
    .{ .start = 0xA6F2, .end = 0xA716 },    .{ .start = 0xA720, .end = 0xA721 },   .{ .start = 0xA789, .end = 0xA78A },
    .{ .start = 0xA7C0, .end = 0xA7C1 },    .{ .start = 0xA7CB, .end = 0xA7F4 },   .{ .start = 0xA828, .end = 0xA82B },
    .{ .start = 0xA82D, .end = 0xA83F },    .{ .start = 0xA874, .end = 0xA87F },   .{ .start = 0xA8C6, .end = 0xA8CF },
    .{ .start = 0xA8DA, .end = 0xA8DF },    .{ .start = 0xA8F8, .end = 0xA8FA },   .{ .start = 0xA8FC, .end = 0xA8FC },
    .{ .start = 0xA92E, .end = 0xA92F },    .{ .start = 0xA954, .end = 0xA95F },   .{ .start = 0xA97D, .end = 0xA97F },
    .{ .start = 0xA9C1, .end = 0xA9CE },    .{ .start = 0xA9DA, .end = 0xA9DF },   .{ .start = 0xA9FF, .end = 0xA9FF },
    .{ .start = 0xAA37, .end = 0xAA3F },    .{ .start = 0xAA4E, .end = 0xAA4F },   .{ .start = 0xAA5A, .end = 0xAA5F },
    .{ .start = 0xAA77, .end = 0xAA79 },    .{ .start = 0xAAC3, .end = 0xAADA },   .{ .start = 0xAADE, .end = 0xAADF },
    .{ .start = 0xAAF0, .end = 0xAAF1 },    .{ .start = 0xAAF7, .end = 0xAB00 },   .{ .start = 0xAB07, .end = 0xAB08 },
    .{ .start = 0xAB0F, .end = 0xAB10 },    .{ .start = 0xAB17, .end = 0xAB1F },   .{ .start = 0xAB27, .end = 0xAB27 },
    .{ .start = 0xAB2F, .end = 0xAB2F },    .{ .start = 0xAB5B, .end = 0xAB5B },   .{ .start = 0xAB6A, .end = 0xAB6F },
    .{ .start = 0xABEB, .end = 0xABEB },    .{ .start = 0xABEE, .end = 0xABEF },   .{ .start = 0xABFA, .end = 0xABFF },
    .{ .start = 0xD7A4, .end = 0xD7AF },    .{ .start = 0xD7C7, .end = 0xD7CA },   .{ .start = 0xD7FC, .end = 0xD7FF },
    .{ .start = 0xE000, .end = 0xF8FF },    .{ .start = 0xFA6E, .end = 0xFA6F },   .{ .start = 0xFADA, .end = 0xFAFF },
    .{ .start = 0xFB07, .end = 0xFB12 },    .{ .start = 0xFB18, .end = 0xFB1C },   .{ .start = 0xFB29, .end = 0xFB29 },
    .{ .start = 0xFB37, .end = 0xFB37 },    .{ .start = 0xFB3D, .end = 0xFB3D },   .{ .start = 0xFB3F, .end = 0xFB3F },
    .{ .start = 0xFB42, .end = 0xFB42 },    .{ .start = 0xFB45, .end = 0xFB45 },   .{ .start = 0xFBB2, .end = 0xFBD2 },
    .{ .start = 0xFD3E, .end = 0xFD4F },    .{ .start = 0xFD90, .end = 0xFD91 },   .{ .start = 0xFDC8, .end = 0xFDEF },
    .{ .start = 0xFDFC, .end = 0xFDFF },    .{ .start = 0xFE10, .end = 0xFE1F },   .{ .start = 0xFE30, .end = 0xFE32 },
    .{ .start = 0xFE35, .end = 0xFE4C },    .{ .start = 0xFE50, .end = 0xFE6F },   .{ .start = 0xFE75, .end = 0xFE75 },
    .{ .start = 0xFEFD, .end = 0xFF0F },    .{ .start = 0xFF1A, .end = 0xFF20 },   .{ .start = 0xFF3B, .end = 0xFF3E },
    .{ .start = 0xFF40, .end = 0xFF40 },    .{ .start = 0xFF5B, .end = 0xFF65 },   .{ .start = 0xFFBF, .end = 0xFFC1 },
    .{ .start = 0xFFC8, .end = 0xFFC9 },    .{ .start = 0xFFD0, .end = 0xFFD1 },   .{ .start = 0xFFD8, .end = 0xFFD9 },
    .{ .start = 0xFFDD, .end = 0xFFFF },    .{ .start = 0x1000C, .end = 0x1000C }, .{ .start = 0x10027, .end = 0x10027 },
    .{ .start = 0x1003B, .end = 0x1003B },  .{ .start = 0x1003E, .end = 0x1003E }, .{ .start = 0x1004E, .end = 0x1004F },
    .{ .start = 0x1005E, .end = 0x1007F },  .{ .start = 0x100FB, .end = 0x1013F }, .{ .start = 0x10175, .end = 0x101FC },
    .{ .start = 0x101FE, .end = 0x1027F },  .{ .start = 0x1029D, .end = 0x1029F }, .{ .start = 0x102D1, .end = 0x102DF },
    .{ .start = 0x102E1, .end = 0x102FF },  .{ .start = 0x10320, .end = 0x1032C }, .{ .start = 0x1034B, .end = 0x1034F },
    .{ .start = 0x1037B, .end = 0x1037F },  .{ .start = 0x1039E, .end = 0x1039F }, .{ .start = 0x103C4, .end = 0x103C7 },
    .{ .start = 0x103D0, .end = 0x103D0 },  .{ .start = 0x103D6, .end = 0x103FF }, .{ .start = 0x1049E, .end = 0x1049F },
    .{ .start = 0x104AA, .end = 0x104AF },  .{ .start = 0x104D4, .end = 0x104D7 }, .{ .start = 0x104FC, .end = 0x104FF },
    .{ .start = 0x10528, .end = 0x1052F },  .{ .start = 0x10564, .end = 0x105FF }, .{ .start = 0x10737, .end = 0x1073F },
    .{ .start = 0x10756, .end = 0x1075F },  .{ .start = 0x10768, .end = 0x107FF }, .{ .start = 0x10806, .end = 0x10807 },
    .{ .start = 0x10809, .end = 0x10809 },  .{ .start = 0x10836, .end = 0x10836 }, .{ .start = 0x10839, .end = 0x1083B },
    .{ .start = 0x1083D, .end = 0x1083E },  .{ .start = 0x10856, .end = 0x1085F }, .{ .start = 0x10877, .end = 0x1087F },
    .{ .start = 0x1089F, .end = 0x108DF },  .{ .start = 0x108F3, .end = 0x108F3 }, .{ .start = 0x108F6, .end = 0x108FF },
    .{ .start = 0x10916, .end = 0x1091F },  .{ .start = 0x1093A, .end = 0x1097F }, .{ .start = 0x109B8, .end = 0x109BD },
    .{ .start = 0x109C0, .end = 0x109FF },  .{ .start = 0x10A04, .end = 0x10A04 }, .{ .start = 0x10A07, .end = 0x10A0B },
    .{ .start = 0x10A14, .end = 0x10A14 },  .{ .start = 0x10A18, .end = 0x10A18 }, .{ .start = 0x10A36, .end = 0x10A37 },
    .{ .start = 0x10A3B, .end = 0x10A3E },  .{ .start = 0x10A40, .end = 0x10A5F }, .{ .start = 0x10A7D, .end = 0x10A7F },
    .{ .start = 0x10A9D, .end = 0x10ABF },  .{ .start = 0x10AC8, .end = 0x10AC8 }, .{ .start = 0x10AE7, .end = 0x10AFF },
    .{ .start = 0x10B36, .end = 0x10B3F },  .{ .start = 0x10B56, .end = 0x10B5F }, .{ .start = 0x10B73, .end = 0x10B7F },
    .{ .start = 0x10B92, .end = 0x10BFF },  .{ .start = 0x10C49, .end = 0x10C7F }, .{ .start = 0x10CB3, .end = 0x10CBF },
    .{ .start = 0x10CF3, .end = 0x10CFF },  .{ .start = 0x10D28, .end = 0x10D2F }, .{ .start = 0x10D3A, .end = 0x10E7F },
    .{ .start = 0x10EAA, .end = 0x10EAA },  .{ .start = 0x10EAD, .end = 0x10EAF }, .{ .start = 0x10EB2, .end = 0x10EFF },
    .{ .start = 0x10F1D, .end = 0x10F26 },  .{ .start = 0x10F28, .end = 0x10F2F }, .{ .start = 0x10F51, .end = 0x10FAF },
    .{ .start = 0x10FC5, .end = 0x10FDF },  .{ .start = 0x10FF7, .end = 0x10FFF }, .{ .start = 0x11047, .end = 0x11065 },
    .{ .start = 0x11070, .end = 0x1107E },  .{ .start = 0x110BB, .end = 0x110CF }, .{ .start = 0x110E9, .end = 0x110EF },
    .{ .start = 0x110FA, .end = 0x110FF },  .{ .start = 0x11135, .end = 0x11135 }, .{ .start = 0x11140, .end = 0x11143 },
    .{ .start = 0x11148, .end = 0x1114F },  .{ .start = 0x11174, .end = 0x11175 }, .{ .start = 0x11177, .end = 0x1117F },
    .{ .start = 0x111C5, .end = 0x111C8 },  .{ .start = 0x111CD, .end = 0x111CD }, .{ .start = 0x111DB, .end = 0x111DB },
    .{ .start = 0x111DD, .end = 0x111FF },  .{ .start = 0x11212, .end = 0x11212 }, .{ .start = 0x11238, .end = 0x1123D },
    .{ .start = 0x1123F, .end = 0x1127F },  .{ .start = 0x11287, .end = 0x11287 }, .{ .start = 0x11289, .end = 0x11289 },
    .{ .start = 0x1128E, .end = 0x1128E },  .{ .start = 0x1129E, .end = 0x1129E }, .{ .start = 0x112A9, .end = 0x112AF },
    .{ .start = 0x112EB, .end = 0x112EF },  .{ .start = 0x112FA, .end = 0x112FF }, .{ .start = 0x11304, .end = 0x11304 },
    .{ .start = 0x1130D, .end = 0x1130E },  .{ .start = 0x11311, .end = 0x11312 }, .{ .start = 0x11329, .end = 0x11329 },
    .{ .start = 0x11331, .end = 0x11331 },  .{ .start = 0x11334, .end = 0x11334 }, .{ .start = 0x1133A, .end = 0x1133A },
    .{ .start = 0x11345, .end = 0x11346 },  .{ .start = 0x11349, .end = 0x1134A }, .{ .start = 0x1134E, .end = 0x1134F },
    .{ .start = 0x11351, .end = 0x11356 },  .{ .start = 0x11358, .end = 0x1135C }, .{ .start = 0x11364, .end = 0x11365 },
    .{ .start = 0x1136D, .end = 0x1136F },  .{ .start = 0x11375, .end = 0x113FF }, .{ .start = 0x1144B, .end = 0x1144F },
    .{ .start = 0x1145A, .end = 0x1145D },  .{ .start = 0x11462, .end = 0x1147F }, .{ .start = 0x114C6, .end = 0x114C6 },
    .{ .start = 0x114C8, .end = 0x114CF },  .{ .start = 0x114DA, .end = 0x1157F }, .{ .start = 0x115B6, .end = 0x115B7 },
    .{ .start = 0x115C1, .end = 0x115D7 },  .{ .start = 0x115DE, .end = 0x115FF }, .{ .start = 0x11641, .end = 0x11643 },
    .{ .start = 0x11645, .end = 0x1164F },  .{ .start = 0x1165A, .end = 0x1167F }, .{ .start = 0x116B9, .end = 0x116BF },
    .{ .start = 0x116CA, .end = 0x116FF },  .{ .start = 0x1171B, .end = 0x1171C }, .{ .start = 0x1172C, .end = 0x1172F },
    .{ .start = 0x1173A, .end = 0x117FF },  .{ .start = 0x1183B, .end = 0x1189F }, .{ .start = 0x118EA, .end = 0x118FE },
    .{ .start = 0x11907, .end = 0x11908 },  .{ .start = 0x1190A, .end = 0x1190B }, .{ .start = 0x11914, .end = 0x11914 },
    .{ .start = 0x11917, .end = 0x11917 },  .{ .start = 0x11936, .end = 0x11936 }, .{ .start = 0x11939, .end = 0x1193A },
    .{ .start = 0x11944, .end = 0x1194F },  .{ .start = 0x1195A, .end = 0x1199F }, .{ .start = 0x119A8, .end = 0x119A9 },
    .{ .start = 0x119D8, .end = 0x119D9 },  .{ .start = 0x119E2, .end = 0x119E2 }, .{ .start = 0x119E5, .end = 0x119FF },
    .{ .start = 0x11A3F, .end = 0x11A46 },  .{ .start = 0x11A48, .end = 0x11A4F }, .{ .start = 0x11A9A, .end = 0x11A9C },
    .{ .start = 0x11A9E, .end = 0x11ABF },  .{ .start = 0x11AF9, .end = 0x11BFF }, .{ .start = 0x11C09, .end = 0x11C09 },
    .{ .start = 0x11C37, .end = 0x11C37 },  .{ .start = 0x11C41, .end = 0x11C4F }, .{ .start = 0x11C5A, .end = 0x11C71 },
    .{ .start = 0x11C90, .end = 0x11C91 },  .{ .start = 0x11CA8, .end = 0x11CA8 }, .{ .start = 0x11CB7, .end = 0x11CFF },
    .{ .start = 0x11D07, .end = 0x11D07 },  .{ .start = 0x11D0A, .end = 0x11D0A }, .{ .start = 0x11D37, .end = 0x11D39 },
    .{ .start = 0x11D3B, .end = 0x11D3B },  .{ .start = 0x11D3E, .end = 0x11D3E }, .{ .start = 0x11D48, .end = 0x11D4F },
    .{ .start = 0x11D5A, .end = 0x11D5F },  .{ .start = 0x11D66, .end = 0x11D66 }, .{ .start = 0x11D69, .end = 0x11D69 },
    .{ .start = 0x11D8F, .end = 0x11D8F },  .{ .start = 0x11D92, .end = 0x11D92 }, .{ .start = 0x11D99, .end = 0x11D9F },
    .{ .start = 0x11DAA, .end = 0x11EDF },  .{ .start = 0x11EF7, .end = 0x11FAF }, .{ .start = 0x11FB1, .end = 0x11FFF },
    .{ .start = 0x1239A, .end = 0x123FF },  .{ .start = 0x1246F, .end = 0x1247F }, .{ .start = 0x12544, .end = 0x12FFF },
    .{ .start = 0x1342F, .end = 0x143FF },  .{ .start = 0x14647, .end = 0x167FF }, .{ .start = 0x16A39, .end = 0x16A3F },
    .{ .start = 0x16A5F, .end = 0x16A5F },  .{ .start = 0x16A6A, .end = 0x16ACF }, .{ .start = 0x16AEE, .end = 0x16AEF },
    .{ .start = 0x16AF5, .end = 0x16AFF },  .{ .start = 0x16B37, .end = 0x16B3F }, .{ .start = 0x16B44, .end = 0x16B4F },
    .{ .start = 0x16B5A, .end = 0x16B62 },  .{ .start = 0x16B78, .end = 0x16B7C }, .{ .start = 0x16B90, .end = 0x16E3F },
    .{ .start = 0x16E80, .end = 0x16EFF },  .{ .start = 0x16F4B, .end = 0x16F4E }, .{ .start = 0x16F88, .end = 0x16F8E },
    .{ .start = 0x16FA0, .end = 0x16FDF },  .{ .start = 0x16FE2, .end = 0x16FE2 }, .{ .start = 0x16FE5, .end = 0x16FEF },
    .{ .start = 0x16FF2, .end = 0x16FFF },  .{ .start = 0x187F8, .end = 0x187FF }, .{ .start = 0x18CD6, .end = 0x18CFF },
    .{ .start = 0x18D09, .end = 0x1AFFF },  .{ .start = 0x1B11F, .end = 0x1B14F }, .{ .start = 0x1B153, .end = 0x1B163 },
    .{ .start = 0x1B168, .end = 0x1B16F },  .{ .start = 0x1B2FC, .end = 0x1BBFF }, .{ .start = 0x1BC6B, .end = 0x1BC6F },
    .{ .start = 0x1BC7D, .end = 0x1BC7F },  .{ .start = 0x1BC89, .end = 0x1BC8F }, .{ .start = 0x1BC9A, .end = 0x1BC9C },
    .{ .start = 0x1BC9F, .end = 0x1D164 },  .{ .start = 0x1D16A, .end = 0x1D16C }, .{ .start = 0x1D173, .end = 0x1D17A },
    .{ .start = 0x1D183, .end = 0x1D184 },  .{ .start = 0x1D18C, .end = 0x1D1A9 }, .{ .start = 0x1D1AE, .end = 0x1D241 },
    .{ .start = 0x1D245, .end = 0x1D3FF },  .{ .start = 0x1D455, .end = 0x1D455 }, .{ .start = 0x1D49D, .end = 0x1D49D },
    .{ .start = 0x1D4A0, .end = 0x1D4A1 },  .{ .start = 0x1D4A3, .end = 0x1D4A4 }, .{ .start = 0x1D4A7, .end = 0x1D4A8 },
    .{ .start = 0x1D4AD, .end = 0x1D4AD },  .{ .start = 0x1D4BA, .end = 0x1D4BA }, .{ .start = 0x1D4BC, .end = 0x1D4BC },
    .{ .start = 0x1D4C4, .end = 0x1D4C4 },  .{ .start = 0x1D506, .end = 0x1D506 }, .{ .start = 0x1D50B, .end = 0x1D50C },
    .{ .start = 0x1D515, .end = 0x1D515 },  .{ .start = 0x1D51D, .end = 0x1D51D }, .{ .start = 0x1D53A, .end = 0x1D53A },
    .{ .start = 0x1D53F, .end = 0x1D53F },  .{ .start = 0x1D545, .end = 0x1D545 }, .{ .start = 0x1D547, .end = 0x1D549 },
    .{ .start = 0x1D551, .end = 0x1D551 },  .{ .start = 0x1D6A6, .end = 0x1D6A7 }, .{ .start = 0x1D6C1, .end = 0x1D6C1 },
    .{ .start = 0x1D6DB, .end = 0x1D6DB },  .{ .start = 0x1D6FB, .end = 0x1D6FB }, .{ .start = 0x1D715, .end = 0x1D715 },
    .{ .start = 0x1D735, .end = 0x1D735 },  .{ .start = 0x1D74F, .end = 0x1D74F }, .{ .start = 0x1D76F, .end = 0x1D76F },
    .{ .start = 0x1D789, .end = 0x1D789 },  .{ .start = 0x1D7A9, .end = 0x1D7A9 }, .{ .start = 0x1D7C3, .end = 0x1D7C3 },
    .{ .start = 0x1D7CC, .end = 0x1D7CD },  .{ .start = 0x1D800, .end = 0x1D9FF }, .{ .start = 0x1DA37, .end = 0x1DA3A },
    .{ .start = 0x1DA6D, .end = 0x1DA74 },  .{ .start = 0x1DA76, .end = 0x1DA83 }, .{ .start = 0x1DA85, .end = 0x1DA9A },
    .{ .start = 0x1DAA0, .end = 0x1DAA0 },  .{ .start = 0x1DAB0, .end = 0x1DFFF }, .{ .start = 0x1E007, .end = 0x1E007 },
    .{ .start = 0x1E019, .end = 0x1E01A },  .{ .start = 0x1E022, .end = 0x1E022 }, .{ .start = 0x1E025, .end = 0x1E025 },
    .{ .start = 0x1E02B, .end = 0x1E0FF },  .{ .start = 0x1E12D, .end = 0x1E12F }, .{ .start = 0x1E13E, .end = 0x1E13F },
    .{ .start = 0x1E14A, .end = 0x1E14D },  .{ .start = 0x1E14F, .end = 0x1E2BF }, .{ .start = 0x1E2FA, .end = 0x1E7FF },
    .{ .start = 0x1E8C5, .end = 0x1E8CF },  .{ .start = 0x1E8D7, .end = 0x1E8FF }, .{ .start = 0x1E94C, .end = 0x1E94F },
    .{ .start = 0x1E95A, .end = 0x1EDFF },  .{ .start = 0x1EE04, .end = 0x1EE04 }, .{ .start = 0x1EE20, .end = 0x1EE20 },
    .{ .start = 0x1EE23, .end = 0x1EE23 },  .{ .start = 0x1EE25, .end = 0x1EE26 }, .{ .start = 0x1EE28, .end = 0x1EE28 },
    .{ .start = 0x1EE33, .end = 0x1EE33 },  .{ .start = 0x1EE38, .end = 0x1EE38 }, .{ .start = 0x1EE3A, .end = 0x1EE3A },
    .{ .start = 0x1EE3C, .end = 0x1EE41 },  .{ .start = 0x1EE43, .end = 0x1EE46 }, .{ .start = 0x1EE48, .end = 0x1EE48 },
    .{ .start = 0x1EE4A, .end = 0x1EE4A },  .{ .start = 0x1EE4C, .end = 0x1EE4C }, .{ .start = 0x1EE50, .end = 0x1EE50 },
    .{ .start = 0x1EE53, .end = 0x1EE53 },  .{ .start = 0x1EE55, .end = 0x1EE56 }, .{ .start = 0x1EE58, .end = 0x1EE58 },
    .{ .start = 0x1EE5A, .end = 0x1EE5A },  .{ .start = 0x1EE5C, .end = 0x1EE5C }, .{ .start = 0x1EE5E, .end = 0x1EE5E },
    .{ .start = 0x1EE60, .end = 0x1EE60 },  .{ .start = 0x1EE63, .end = 0x1EE63 }, .{ .start = 0x1EE65, .end = 0x1EE66 },
    .{ .start = 0x1EE6B, .end = 0x1EE6B },  .{ .start = 0x1EE73, .end = 0x1EE73 }, .{ .start = 0x1EE78, .end = 0x1EE78 },
    .{ .start = 0x1EE7D, .end = 0x1EE7D },  .{ .start = 0x1EE7F, .end = 0x1EE7F }, .{ .start = 0x1EE8A, .end = 0x1EE8A },
    .{ .start = 0x1EE9C, .end = 0x1EEA0 },  .{ .start = 0x1EEA4, .end = 0x1EEA4 }, .{ .start = 0x1EEAA, .end = 0x1EEAA },
    .{ .start = 0x1EEBC, .end = 0x1F12F },  .{ .start = 0x1F14A, .end = 0x1F14F }, .{ .start = 0x1F16A, .end = 0x1F16F },
    .{ .start = 0x1F18A, .end = 0x1FBEF },  .{ .start = 0x1FBFA, .end = 0x1FFFF }, .{ .start = 0x2A6DE, .end = 0x2A6FF },
    .{ .start = 0x2B735, .end = 0x2B73F },  .{ .start = 0x2B81E, .end = 0x2B81F }, .{ .start = 0x2CEA2, .end = 0x2CEAF },
    .{ .start = 0x2EBE1, .end = 0x2F7FF },  .{ .start = 0x2FA1E, .end = 0x2FFFF }, .{ .start = 0x3134B, .end = 0xE00FF },
    .{ .start = 0xE01F0, .end = 0x10FFFF },
};

const lowercase_ranges = [_]LowercaseRange{
    .{ .start = 0x41, .end = 0x5A, .delta = 32 },         .{ .start = 0xC0, .end = 0xD6, .delta = 32 },
    .{ .start = 0xD8, .end = 0xDE, .delta = 32 },         .{ .start = 0x100, .end = 0x100, .delta = 1 },
    .{ .start = 0x102, .end = 0x102, .delta = 1 },        .{ .start = 0x104, .end = 0x104, .delta = 1 },
    .{ .start = 0x106, .end = 0x106, .delta = 1 },        .{ .start = 0x108, .end = 0x108, .delta = 1 },
    .{ .start = 0x10A, .end = 0x10A, .delta = 1 },        .{ .start = 0x10C, .end = 0x10C, .delta = 1 },
    .{ .start = 0x10E, .end = 0x10E, .delta = 1 },        .{ .start = 0x110, .end = 0x110, .delta = 1 },
    .{ .start = 0x112, .end = 0x112, .delta = 1 },        .{ .start = 0x114, .end = 0x114, .delta = 1 },
    .{ .start = 0x116, .end = 0x116, .delta = 1 },        .{ .start = 0x118, .end = 0x118, .delta = 1 },
    .{ .start = 0x11A, .end = 0x11A, .delta = 1 },        .{ .start = 0x11C, .end = 0x11C, .delta = 1 },
    .{ .start = 0x11E, .end = 0x11E, .delta = 1 },        .{ .start = 0x120, .end = 0x120, .delta = 1 },
    .{ .start = 0x122, .end = 0x122, .delta = 1 },        .{ .start = 0x124, .end = 0x124, .delta = 1 },
    .{ .start = 0x126, .end = 0x126, .delta = 1 },        .{ .start = 0x128, .end = 0x128, .delta = 1 },
    .{ .start = 0x12A, .end = 0x12A, .delta = 1 },        .{ .start = 0x12C, .end = 0x12C, .delta = 1 },
    .{ .start = 0x12E, .end = 0x12E, .delta = 1 },        .{ .start = 0x132, .end = 0x132, .delta = 1 },
    .{ .start = 0x134, .end = 0x134, .delta = 1 },        .{ .start = 0x136, .end = 0x136, .delta = 1 },
    .{ .start = 0x139, .end = 0x139, .delta = 1 },        .{ .start = 0x13B, .end = 0x13B, .delta = 1 },
    .{ .start = 0x13D, .end = 0x13D, .delta = 1 },        .{ .start = 0x13F, .end = 0x13F, .delta = 1 },
    .{ .start = 0x141, .end = 0x141, .delta = 1 },        .{ .start = 0x143, .end = 0x143, .delta = 1 },
    .{ .start = 0x145, .end = 0x145, .delta = 1 },        .{ .start = 0x147, .end = 0x147, .delta = 1 },
    .{ .start = 0x14A, .end = 0x14A, .delta = 1 },        .{ .start = 0x14C, .end = 0x14C, .delta = 1 },
    .{ .start = 0x14E, .end = 0x14E, .delta = 1 },        .{ .start = 0x150, .end = 0x150, .delta = 1 },
    .{ .start = 0x152, .end = 0x152, .delta = 1 },        .{ .start = 0x154, .end = 0x154, .delta = 1 },
    .{ .start = 0x156, .end = 0x156, .delta = 1 },        .{ .start = 0x158, .end = 0x158, .delta = 1 },
    .{ .start = 0x15A, .end = 0x15A, .delta = 1 },        .{ .start = 0x15C, .end = 0x15C, .delta = 1 },
    .{ .start = 0x15E, .end = 0x15E, .delta = 1 },        .{ .start = 0x160, .end = 0x160, .delta = 1 },
    .{ .start = 0x162, .end = 0x162, .delta = 1 },        .{ .start = 0x164, .end = 0x164, .delta = 1 },
    .{ .start = 0x166, .end = 0x166, .delta = 1 },        .{ .start = 0x168, .end = 0x168, .delta = 1 },
    .{ .start = 0x16A, .end = 0x16A, .delta = 1 },        .{ .start = 0x16C, .end = 0x16C, .delta = 1 },
    .{ .start = 0x16E, .end = 0x16E, .delta = 1 },        .{ .start = 0x170, .end = 0x170, .delta = 1 },
    .{ .start = 0x172, .end = 0x172, .delta = 1 },        .{ .start = 0x174, .end = 0x174, .delta = 1 },
    .{ .start = 0x176, .end = 0x176, .delta = 1 },        .{ .start = 0x178, .end = 0x178, .delta = -121 },
    .{ .start = 0x179, .end = 0x179, .delta = 1 },        .{ .start = 0x17B, .end = 0x17B, .delta = 1 },
    .{ .start = 0x17D, .end = 0x17D, .delta = 1 },        .{ .start = 0x181, .end = 0x181, .delta = 210 },
    .{ .start = 0x182, .end = 0x182, .delta = 1 },        .{ .start = 0x184, .end = 0x184, .delta = 1 },
    .{ .start = 0x186, .end = 0x186, .delta = 206 },      .{ .start = 0x187, .end = 0x187, .delta = 1 },
    .{ .start = 0x189, .end = 0x18A, .delta = 205 },      .{ .start = 0x18B, .end = 0x18B, .delta = 1 },
    .{ .start = 0x18E, .end = 0x18E, .delta = 79 },       .{ .start = 0x18F, .end = 0x18F, .delta = 202 },
    .{ .start = 0x190, .end = 0x190, .delta = 203 },      .{ .start = 0x191, .end = 0x191, .delta = 1 },
    .{ .start = 0x193, .end = 0x193, .delta = 205 },      .{ .start = 0x194, .end = 0x194, .delta = 207 },
    .{ .start = 0x196, .end = 0x196, .delta = 211 },      .{ .start = 0x197, .end = 0x197, .delta = 209 },
    .{ .start = 0x198, .end = 0x198, .delta = 1 },        .{ .start = 0x19C, .end = 0x19C, .delta = 211 },
    .{ .start = 0x19D, .end = 0x19D, .delta = 213 },      .{ .start = 0x19F, .end = 0x19F, .delta = 214 },
    .{ .start = 0x1A0, .end = 0x1A0, .delta = 1 },        .{ .start = 0x1A2, .end = 0x1A2, .delta = 1 },
    .{ .start = 0x1A4, .end = 0x1A4, .delta = 1 },        .{ .start = 0x1A6, .end = 0x1A6, .delta = 218 },
    .{ .start = 0x1A7, .end = 0x1A7, .delta = 1 },        .{ .start = 0x1A9, .end = 0x1A9, .delta = 218 },
    .{ .start = 0x1AC, .end = 0x1AC, .delta = 1 },        .{ .start = 0x1AE, .end = 0x1AE, .delta = 218 },
    .{ .start = 0x1AF, .end = 0x1AF, .delta = 1 },        .{ .start = 0x1B1, .end = 0x1B2, .delta = 217 },
    .{ .start = 0x1B3, .end = 0x1B3, .delta = 1 },        .{ .start = 0x1B5, .end = 0x1B5, .delta = 1 },
    .{ .start = 0x1B7, .end = 0x1B7, .delta = 219 },      .{ .start = 0x1B8, .end = 0x1B8, .delta = 1 },
    .{ .start = 0x1BC, .end = 0x1BC, .delta = 1 },        .{ .start = 0x1C4, .end = 0x1C4, .delta = 2 },
    .{ .start = 0x1C5, .end = 0x1C5, .delta = 1 },        .{ .start = 0x1C7, .end = 0x1C7, .delta = 2 },
    .{ .start = 0x1C8, .end = 0x1C8, .delta = 1 },        .{ .start = 0x1CA, .end = 0x1CA, .delta = 2 },
    .{ .start = 0x1CB, .end = 0x1CB, .delta = 1 },        .{ .start = 0x1CD, .end = 0x1CD, .delta = 1 },
    .{ .start = 0x1CF, .end = 0x1CF, .delta = 1 },        .{ .start = 0x1D1, .end = 0x1D1, .delta = 1 },
    .{ .start = 0x1D3, .end = 0x1D3, .delta = 1 },        .{ .start = 0x1D5, .end = 0x1D5, .delta = 1 },
    .{ .start = 0x1D7, .end = 0x1D7, .delta = 1 },        .{ .start = 0x1D9, .end = 0x1D9, .delta = 1 },
    .{ .start = 0x1DB, .end = 0x1DB, .delta = 1 },        .{ .start = 0x1DE, .end = 0x1DE, .delta = 1 },
    .{ .start = 0x1E0, .end = 0x1E0, .delta = 1 },        .{ .start = 0x1E2, .end = 0x1E2, .delta = 1 },
    .{ .start = 0x1E4, .end = 0x1E4, .delta = 1 },        .{ .start = 0x1E6, .end = 0x1E6, .delta = 1 },
    .{ .start = 0x1E8, .end = 0x1E8, .delta = 1 },        .{ .start = 0x1EA, .end = 0x1EA, .delta = 1 },
    .{ .start = 0x1EC, .end = 0x1EC, .delta = 1 },        .{ .start = 0x1EE, .end = 0x1EE, .delta = 1 },
    .{ .start = 0x1F1, .end = 0x1F1, .delta = 2 },        .{ .start = 0x1F2, .end = 0x1F2, .delta = 1 },
    .{ .start = 0x1F4, .end = 0x1F4, .delta = 1 },        .{ .start = 0x1F6, .end = 0x1F6, .delta = -97 },
    .{ .start = 0x1F7, .end = 0x1F7, .delta = -56 },      .{ .start = 0x1F8, .end = 0x1F8, .delta = 1 },
    .{ .start = 0x1FA, .end = 0x1FA, .delta = 1 },        .{ .start = 0x1FC, .end = 0x1FC, .delta = 1 },
    .{ .start = 0x1FE, .end = 0x1FE, .delta = 1 },        .{ .start = 0x200, .end = 0x200, .delta = 1 },
    .{ .start = 0x202, .end = 0x202, .delta = 1 },        .{ .start = 0x204, .end = 0x204, .delta = 1 },
    .{ .start = 0x206, .end = 0x206, .delta = 1 },        .{ .start = 0x208, .end = 0x208, .delta = 1 },
    .{ .start = 0x20A, .end = 0x20A, .delta = 1 },        .{ .start = 0x20C, .end = 0x20C, .delta = 1 },
    .{ .start = 0x20E, .end = 0x20E, .delta = 1 },        .{ .start = 0x210, .end = 0x210, .delta = 1 },
    .{ .start = 0x212, .end = 0x212, .delta = 1 },        .{ .start = 0x214, .end = 0x214, .delta = 1 },
    .{ .start = 0x216, .end = 0x216, .delta = 1 },        .{ .start = 0x218, .end = 0x218, .delta = 1 },
    .{ .start = 0x21A, .end = 0x21A, .delta = 1 },        .{ .start = 0x21C, .end = 0x21C, .delta = 1 },
    .{ .start = 0x21E, .end = 0x21E, .delta = 1 },        .{ .start = 0x220, .end = 0x220, .delta = -130 },
    .{ .start = 0x222, .end = 0x222, .delta = 1 },        .{ .start = 0x224, .end = 0x224, .delta = 1 },
    .{ .start = 0x226, .end = 0x226, .delta = 1 },        .{ .start = 0x228, .end = 0x228, .delta = 1 },
    .{ .start = 0x22A, .end = 0x22A, .delta = 1 },        .{ .start = 0x22C, .end = 0x22C, .delta = 1 },
    .{ .start = 0x22E, .end = 0x22E, .delta = 1 },        .{ .start = 0x230, .end = 0x230, .delta = 1 },
    .{ .start = 0x232, .end = 0x232, .delta = 1 },        .{ .start = 0x23A, .end = 0x23A, .delta = 10795 },
    .{ .start = 0x23B, .end = 0x23B, .delta = 1 },        .{ .start = 0x23D, .end = 0x23D, .delta = -163 },
    .{ .start = 0x23E, .end = 0x23E, .delta = 10792 },    .{ .start = 0x241, .end = 0x241, .delta = 1 },
    .{ .start = 0x243, .end = 0x243, .delta = -195 },     .{ .start = 0x244, .end = 0x244, .delta = 69 },
    .{ .start = 0x245, .end = 0x245, .delta = 71 },       .{ .start = 0x246, .end = 0x246, .delta = 1 },
    .{ .start = 0x248, .end = 0x248, .delta = 1 },        .{ .start = 0x24A, .end = 0x24A, .delta = 1 },
    .{ .start = 0x24C, .end = 0x24C, .delta = 1 },        .{ .start = 0x24E, .end = 0x24E, .delta = 1 },
    .{ .start = 0x370, .end = 0x370, .delta = 1 },        .{ .start = 0x372, .end = 0x372, .delta = 1 },
    .{ .start = 0x376, .end = 0x376, .delta = 1 },        .{ .start = 0x37F, .end = 0x37F, .delta = 116 },
    .{ .start = 0x386, .end = 0x386, .delta = 38 },       .{ .start = 0x388, .end = 0x38A, .delta = 37 },
    .{ .start = 0x38C, .end = 0x38C, .delta = 64 },       .{ .start = 0x38E, .end = 0x38F, .delta = 63 },
    .{ .start = 0x391, .end = 0x3A1, .delta = 32 },       .{ .start = 0x3A3, .end = 0x3AB, .delta = 32 },
    .{ .start = 0x3CF, .end = 0x3CF, .delta = 8 },        .{ .start = 0x3D8, .end = 0x3D8, .delta = 1 },
    .{ .start = 0x3DA, .end = 0x3DA, .delta = 1 },        .{ .start = 0x3DC, .end = 0x3DC, .delta = 1 },
    .{ .start = 0x3DE, .end = 0x3DE, .delta = 1 },        .{ .start = 0x3E0, .end = 0x3E0, .delta = 1 },
    .{ .start = 0x3E2, .end = 0x3E2, .delta = 1 },        .{ .start = 0x3E4, .end = 0x3E4, .delta = 1 },
    .{ .start = 0x3E6, .end = 0x3E6, .delta = 1 },        .{ .start = 0x3E8, .end = 0x3E8, .delta = 1 },
    .{ .start = 0x3EA, .end = 0x3EA, .delta = 1 },        .{ .start = 0x3EC, .end = 0x3EC, .delta = 1 },
    .{ .start = 0x3EE, .end = 0x3EE, .delta = 1 },        .{ .start = 0x3F4, .end = 0x3F4, .delta = -60 },
    .{ .start = 0x3F7, .end = 0x3F7, .delta = 1 },        .{ .start = 0x3F9, .end = 0x3F9, .delta = -7 },
    .{ .start = 0x3FA, .end = 0x3FA, .delta = 1 },        .{ .start = 0x3FD, .end = 0x3FF, .delta = -130 },
    .{ .start = 0x400, .end = 0x40F, .delta = 80 },       .{ .start = 0x410, .end = 0x42F, .delta = 32 },
    .{ .start = 0x460, .end = 0x460, .delta = 1 },        .{ .start = 0x462, .end = 0x462, .delta = 1 },
    .{ .start = 0x464, .end = 0x464, .delta = 1 },        .{ .start = 0x466, .end = 0x466, .delta = 1 },
    .{ .start = 0x468, .end = 0x468, .delta = 1 },        .{ .start = 0x46A, .end = 0x46A, .delta = 1 },
    .{ .start = 0x46C, .end = 0x46C, .delta = 1 },        .{ .start = 0x46E, .end = 0x46E, .delta = 1 },
    .{ .start = 0x470, .end = 0x470, .delta = 1 },        .{ .start = 0x472, .end = 0x472, .delta = 1 },
    .{ .start = 0x474, .end = 0x474, .delta = 1 },        .{ .start = 0x476, .end = 0x476, .delta = 1 },
    .{ .start = 0x478, .end = 0x478, .delta = 1 },        .{ .start = 0x47A, .end = 0x47A, .delta = 1 },
    .{ .start = 0x47C, .end = 0x47C, .delta = 1 },        .{ .start = 0x47E, .end = 0x47E, .delta = 1 },
    .{ .start = 0x480, .end = 0x480, .delta = 1 },        .{ .start = 0x48A, .end = 0x48A, .delta = 1 },
    .{ .start = 0x48C, .end = 0x48C, .delta = 1 },        .{ .start = 0x48E, .end = 0x48E, .delta = 1 },
    .{ .start = 0x490, .end = 0x490, .delta = 1 },        .{ .start = 0x492, .end = 0x492, .delta = 1 },
    .{ .start = 0x494, .end = 0x494, .delta = 1 },        .{ .start = 0x496, .end = 0x496, .delta = 1 },
    .{ .start = 0x498, .end = 0x498, .delta = 1 },        .{ .start = 0x49A, .end = 0x49A, .delta = 1 },
    .{ .start = 0x49C, .end = 0x49C, .delta = 1 },        .{ .start = 0x49E, .end = 0x49E, .delta = 1 },
    .{ .start = 0x4A0, .end = 0x4A0, .delta = 1 },        .{ .start = 0x4A2, .end = 0x4A2, .delta = 1 },
    .{ .start = 0x4A4, .end = 0x4A4, .delta = 1 },        .{ .start = 0x4A6, .end = 0x4A6, .delta = 1 },
    .{ .start = 0x4A8, .end = 0x4A8, .delta = 1 },        .{ .start = 0x4AA, .end = 0x4AA, .delta = 1 },
    .{ .start = 0x4AC, .end = 0x4AC, .delta = 1 },        .{ .start = 0x4AE, .end = 0x4AE, .delta = 1 },
    .{ .start = 0x4B0, .end = 0x4B0, .delta = 1 },        .{ .start = 0x4B2, .end = 0x4B2, .delta = 1 },
    .{ .start = 0x4B4, .end = 0x4B4, .delta = 1 },        .{ .start = 0x4B6, .end = 0x4B6, .delta = 1 },
    .{ .start = 0x4B8, .end = 0x4B8, .delta = 1 },        .{ .start = 0x4BA, .end = 0x4BA, .delta = 1 },
    .{ .start = 0x4BC, .end = 0x4BC, .delta = 1 },        .{ .start = 0x4BE, .end = 0x4BE, .delta = 1 },
    .{ .start = 0x4C0, .end = 0x4C0, .delta = 15 },       .{ .start = 0x4C1, .end = 0x4C1, .delta = 1 },
    .{ .start = 0x4C3, .end = 0x4C3, .delta = 1 },        .{ .start = 0x4C5, .end = 0x4C5, .delta = 1 },
    .{ .start = 0x4C7, .end = 0x4C7, .delta = 1 },        .{ .start = 0x4C9, .end = 0x4C9, .delta = 1 },
    .{ .start = 0x4CB, .end = 0x4CB, .delta = 1 },        .{ .start = 0x4CD, .end = 0x4CD, .delta = 1 },
    .{ .start = 0x4D0, .end = 0x4D0, .delta = 1 },        .{ .start = 0x4D2, .end = 0x4D2, .delta = 1 },
    .{ .start = 0x4D4, .end = 0x4D4, .delta = 1 },        .{ .start = 0x4D6, .end = 0x4D6, .delta = 1 },
    .{ .start = 0x4D8, .end = 0x4D8, .delta = 1 },        .{ .start = 0x4DA, .end = 0x4DA, .delta = 1 },
    .{ .start = 0x4DC, .end = 0x4DC, .delta = 1 },        .{ .start = 0x4DE, .end = 0x4DE, .delta = 1 },
    .{ .start = 0x4E0, .end = 0x4E0, .delta = 1 },        .{ .start = 0x4E2, .end = 0x4E2, .delta = 1 },
    .{ .start = 0x4E4, .end = 0x4E4, .delta = 1 },        .{ .start = 0x4E6, .end = 0x4E6, .delta = 1 },
    .{ .start = 0x4E8, .end = 0x4E8, .delta = 1 },        .{ .start = 0x4EA, .end = 0x4EA, .delta = 1 },
    .{ .start = 0x4EC, .end = 0x4EC, .delta = 1 },        .{ .start = 0x4EE, .end = 0x4EE, .delta = 1 },
    .{ .start = 0x4F0, .end = 0x4F0, .delta = 1 },        .{ .start = 0x4F2, .end = 0x4F2, .delta = 1 },
    .{ .start = 0x4F4, .end = 0x4F4, .delta = 1 },        .{ .start = 0x4F6, .end = 0x4F6, .delta = 1 },
    .{ .start = 0x4F8, .end = 0x4F8, .delta = 1 },        .{ .start = 0x4FA, .end = 0x4FA, .delta = 1 },
    .{ .start = 0x4FC, .end = 0x4FC, .delta = 1 },        .{ .start = 0x4FE, .end = 0x4FE, .delta = 1 },
    .{ .start = 0x500, .end = 0x500, .delta = 1 },        .{ .start = 0x502, .end = 0x502, .delta = 1 },
    .{ .start = 0x504, .end = 0x504, .delta = 1 },        .{ .start = 0x506, .end = 0x506, .delta = 1 },
    .{ .start = 0x508, .end = 0x508, .delta = 1 },        .{ .start = 0x50A, .end = 0x50A, .delta = 1 },
    .{ .start = 0x50C, .end = 0x50C, .delta = 1 },        .{ .start = 0x50E, .end = 0x50E, .delta = 1 },
    .{ .start = 0x510, .end = 0x510, .delta = 1 },        .{ .start = 0x512, .end = 0x512, .delta = 1 },
    .{ .start = 0x514, .end = 0x514, .delta = 1 },        .{ .start = 0x516, .end = 0x516, .delta = 1 },
    .{ .start = 0x518, .end = 0x518, .delta = 1 },        .{ .start = 0x51A, .end = 0x51A, .delta = 1 },
    .{ .start = 0x51C, .end = 0x51C, .delta = 1 },        .{ .start = 0x51E, .end = 0x51E, .delta = 1 },
    .{ .start = 0x520, .end = 0x520, .delta = 1 },        .{ .start = 0x522, .end = 0x522, .delta = 1 },
    .{ .start = 0x524, .end = 0x524, .delta = 1 },        .{ .start = 0x526, .end = 0x526, .delta = 1 },
    .{ .start = 0x528, .end = 0x528, .delta = 1 },        .{ .start = 0x52A, .end = 0x52A, .delta = 1 },
    .{ .start = 0x52C, .end = 0x52C, .delta = 1 },        .{ .start = 0x52E, .end = 0x52E, .delta = 1 },
    .{ .start = 0x531, .end = 0x556, .delta = 48 },       .{ .start = 0x10A0, .end = 0x10C5, .delta = 7264 },
    .{ .start = 0x10C7, .end = 0x10C7, .delta = 7264 },   .{ .start = 0x10CD, .end = 0x10CD, .delta = 7264 },
    .{ .start = 0x13A0, .end = 0x13EF, .delta = 38864 },  .{ .start = 0x13F0, .end = 0x13F5, .delta = 8 },
    .{ .start = 0x1C89, .end = 0x1C89, .delta = 1 },      .{ .start = 0x1C90, .end = 0x1CBA, .delta = -3008 },
    .{ .start = 0x1CBD, .end = 0x1CBF, .delta = -3008 },  .{ .start = 0x1E00, .end = 0x1E00, .delta = 1 },
    .{ .start = 0x1E02, .end = 0x1E02, .delta = 1 },      .{ .start = 0x1E04, .end = 0x1E04, .delta = 1 },
    .{ .start = 0x1E06, .end = 0x1E06, .delta = 1 },      .{ .start = 0x1E08, .end = 0x1E08, .delta = 1 },
    .{ .start = 0x1E0A, .end = 0x1E0A, .delta = 1 },      .{ .start = 0x1E0C, .end = 0x1E0C, .delta = 1 },
    .{ .start = 0x1E0E, .end = 0x1E0E, .delta = 1 },      .{ .start = 0x1E10, .end = 0x1E10, .delta = 1 },
    .{ .start = 0x1E12, .end = 0x1E12, .delta = 1 },      .{ .start = 0x1E14, .end = 0x1E14, .delta = 1 },
    .{ .start = 0x1E16, .end = 0x1E16, .delta = 1 },      .{ .start = 0x1E18, .end = 0x1E18, .delta = 1 },
    .{ .start = 0x1E1A, .end = 0x1E1A, .delta = 1 },      .{ .start = 0x1E1C, .end = 0x1E1C, .delta = 1 },
    .{ .start = 0x1E1E, .end = 0x1E1E, .delta = 1 },      .{ .start = 0x1E20, .end = 0x1E20, .delta = 1 },
    .{ .start = 0x1E22, .end = 0x1E22, .delta = 1 },      .{ .start = 0x1E24, .end = 0x1E24, .delta = 1 },
    .{ .start = 0x1E26, .end = 0x1E26, .delta = 1 },      .{ .start = 0x1E28, .end = 0x1E28, .delta = 1 },
    .{ .start = 0x1E2A, .end = 0x1E2A, .delta = 1 },      .{ .start = 0x1E2C, .end = 0x1E2C, .delta = 1 },
    .{ .start = 0x1E2E, .end = 0x1E2E, .delta = 1 },      .{ .start = 0x1E30, .end = 0x1E30, .delta = 1 },
    .{ .start = 0x1E32, .end = 0x1E32, .delta = 1 },      .{ .start = 0x1E34, .end = 0x1E34, .delta = 1 },
    .{ .start = 0x1E36, .end = 0x1E36, .delta = 1 },      .{ .start = 0x1E38, .end = 0x1E38, .delta = 1 },
    .{ .start = 0x1E3A, .end = 0x1E3A, .delta = 1 },      .{ .start = 0x1E3C, .end = 0x1E3C, .delta = 1 },
    .{ .start = 0x1E3E, .end = 0x1E3E, .delta = 1 },      .{ .start = 0x1E40, .end = 0x1E40, .delta = 1 },
    .{ .start = 0x1E42, .end = 0x1E42, .delta = 1 },      .{ .start = 0x1E44, .end = 0x1E44, .delta = 1 },
    .{ .start = 0x1E46, .end = 0x1E46, .delta = 1 },      .{ .start = 0x1E48, .end = 0x1E48, .delta = 1 },
    .{ .start = 0x1E4A, .end = 0x1E4A, .delta = 1 },      .{ .start = 0x1E4C, .end = 0x1E4C, .delta = 1 },
    .{ .start = 0x1E4E, .end = 0x1E4E, .delta = 1 },      .{ .start = 0x1E50, .end = 0x1E50, .delta = 1 },
    .{ .start = 0x1E52, .end = 0x1E52, .delta = 1 },      .{ .start = 0x1E54, .end = 0x1E54, .delta = 1 },
    .{ .start = 0x1E56, .end = 0x1E56, .delta = 1 },      .{ .start = 0x1E58, .end = 0x1E58, .delta = 1 },
    .{ .start = 0x1E5A, .end = 0x1E5A, .delta = 1 },      .{ .start = 0x1E5C, .end = 0x1E5C, .delta = 1 },
    .{ .start = 0x1E5E, .end = 0x1E5E, .delta = 1 },      .{ .start = 0x1E60, .end = 0x1E60, .delta = 1 },
    .{ .start = 0x1E62, .end = 0x1E62, .delta = 1 },      .{ .start = 0x1E64, .end = 0x1E64, .delta = 1 },
    .{ .start = 0x1E66, .end = 0x1E66, .delta = 1 },      .{ .start = 0x1E68, .end = 0x1E68, .delta = 1 },
    .{ .start = 0x1E6A, .end = 0x1E6A, .delta = 1 },      .{ .start = 0x1E6C, .end = 0x1E6C, .delta = 1 },
    .{ .start = 0x1E6E, .end = 0x1E6E, .delta = 1 },      .{ .start = 0x1E70, .end = 0x1E70, .delta = 1 },
    .{ .start = 0x1E72, .end = 0x1E72, .delta = 1 },      .{ .start = 0x1E74, .end = 0x1E74, .delta = 1 },
    .{ .start = 0x1E76, .end = 0x1E76, .delta = 1 },      .{ .start = 0x1E78, .end = 0x1E78, .delta = 1 },
    .{ .start = 0x1E7A, .end = 0x1E7A, .delta = 1 },      .{ .start = 0x1E7C, .end = 0x1E7C, .delta = 1 },
    .{ .start = 0x1E7E, .end = 0x1E7E, .delta = 1 },      .{ .start = 0x1E80, .end = 0x1E80, .delta = 1 },
    .{ .start = 0x1E82, .end = 0x1E82, .delta = 1 },      .{ .start = 0x1E84, .end = 0x1E84, .delta = 1 },
    .{ .start = 0x1E86, .end = 0x1E86, .delta = 1 },      .{ .start = 0x1E88, .end = 0x1E88, .delta = 1 },
    .{ .start = 0x1E8A, .end = 0x1E8A, .delta = 1 },      .{ .start = 0x1E8C, .end = 0x1E8C, .delta = 1 },
    .{ .start = 0x1E8E, .end = 0x1E8E, .delta = 1 },      .{ .start = 0x1E90, .end = 0x1E90, .delta = 1 },
    .{ .start = 0x1E92, .end = 0x1E92, .delta = 1 },      .{ .start = 0x1E94, .end = 0x1E94, .delta = 1 },
    .{ .start = 0x1E9E, .end = 0x1E9E, .delta = -7615 },  .{ .start = 0x1EA0, .end = 0x1EA0, .delta = 1 },
    .{ .start = 0x1EA2, .end = 0x1EA2, .delta = 1 },      .{ .start = 0x1EA4, .end = 0x1EA4, .delta = 1 },
    .{ .start = 0x1EA6, .end = 0x1EA6, .delta = 1 },      .{ .start = 0x1EA8, .end = 0x1EA8, .delta = 1 },
    .{ .start = 0x1EAA, .end = 0x1EAA, .delta = 1 },      .{ .start = 0x1EAC, .end = 0x1EAC, .delta = 1 },
    .{ .start = 0x1EAE, .end = 0x1EAE, .delta = 1 },      .{ .start = 0x1EB0, .end = 0x1EB0, .delta = 1 },
    .{ .start = 0x1EB2, .end = 0x1EB2, .delta = 1 },      .{ .start = 0x1EB4, .end = 0x1EB4, .delta = 1 },
    .{ .start = 0x1EB6, .end = 0x1EB6, .delta = 1 },      .{ .start = 0x1EB8, .end = 0x1EB8, .delta = 1 },
    .{ .start = 0x1EBA, .end = 0x1EBA, .delta = 1 },      .{ .start = 0x1EBC, .end = 0x1EBC, .delta = 1 },
    .{ .start = 0x1EBE, .end = 0x1EBE, .delta = 1 },      .{ .start = 0x1EC0, .end = 0x1EC0, .delta = 1 },
    .{ .start = 0x1EC2, .end = 0x1EC2, .delta = 1 },      .{ .start = 0x1EC4, .end = 0x1EC4, .delta = 1 },
    .{ .start = 0x1EC6, .end = 0x1EC6, .delta = 1 },      .{ .start = 0x1EC8, .end = 0x1EC8, .delta = 1 },
    .{ .start = 0x1ECA, .end = 0x1ECA, .delta = 1 },      .{ .start = 0x1ECC, .end = 0x1ECC, .delta = 1 },
    .{ .start = 0x1ECE, .end = 0x1ECE, .delta = 1 },      .{ .start = 0x1ED0, .end = 0x1ED0, .delta = 1 },
    .{ .start = 0x1ED2, .end = 0x1ED2, .delta = 1 },      .{ .start = 0x1ED4, .end = 0x1ED4, .delta = 1 },
    .{ .start = 0x1ED6, .end = 0x1ED6, .delta = 1 },      .{ .start = 0x1ED8, .end = 0x1ED8, .delta = 1 },
    .{ .start = 0x1EDA, .end = 0x1EDA, .delta = 1 },      .{ .start = 0x1EDC, .end = 0x1EDC, .delta = 1 },
    .{ .start = 0x1EDE, .end = 0x1EDE, .delta = 1 },      .{ .start = 0x1EE0, .end = 0x1EE0, .delta = 1 },
    .{ .start = 0x1EE2, .end = 0x1EE2, .delta = 1 },      .{ .start = 0x1EE4, .end = 0x1EE4, .delta = 1 },
    .{ .start = 0x1EE6, .end = 0x1EE6, .delta = 1 },      .{ .start = 0x1EE8, .end = 0x1EE8, .delta = 1 },
    .{ .start = 0x1EEA, .end = 0x1EEA, .delta = 1 },      .{ .start = 0x1EEC, .end = 0x1EEC, .delta = 1 },
    .{ .start = 0x1EEE, .end = 0x1EEE, .delta = 1 },      .{ .start = 0x1EF0, .end = 0x1EF0, .delta = 1 },
    .{ .start = 0x1EF2, .end = 0x1EF2, .delta = 1 },      .{ .start = 0x1EF4, .end = 0x1EF4, .delta = 1 },
    .{ .start = 0x1EF6, .end = 0x1EF6, .delta = 1 },      .{ .start = 0x1EF8, .end = 0x1EF8, .delta = 1 },
    .{ .start = 0x1EFA, .end = 0x1EFA, .delta = 1 },      .{ .start = 0x1EFC, .end = 0x1EFC, .delta = 1 },
    .{ .start = 0x1EFE, .end = 0x1EFE, .delta = 1 },      .{ .start = 0x1F08, .end = 0x1F0F, .delta = -8 },
    .{ .start = 0x1F18, .end = 0x1F1D, .delta = -8 },     .{ .start = 0x1F28, .end = 0x1F2F, .delta = -8 },
    .{ .start = 0x1F38, .end = 0x1F3F, .delta = -8 },     .{ .start = 0x1F48, .end = 0x1F4D, .delta = -8 },
    .{ .start = 0x1F59, .end = 0x1F59, .delta = -8 },     .{ .start = 0x1F5B, .end = 0x1F5B, .delta = -8 },
    .{ .start = 0x1F5D, .end = 0x1F5D, .delta = -8 },     .{ .start = 0x1F5F, .end = 0x1F5F, .delta = -8 },
    .{ .start = 0x1F68, .end = 0x1F6F, .delta = -8 },     .{ .start = 0x1F88, .end = 0x1F8F, .delta = -8 },
    .{ .start = 0x1F98, .end = 0x1F9F, .delta = -8 },     .{ .start = 0x1FA8, .end = 0x1FAF, .delta = -8 },
    .{ .start = 0x1FB8, .end = 0x1FB9, .delta = -8 },     .{ .start = 0x1FBA, .end = 0x1FBB, .delta = -74 },
    .{ .start = 0x1FBC, .end = 0x1FBC, .delta = -9 },     .{ .start = 0x1FC8, .end = 0x1FCB, .delta = -86 },
    .{ .start = 0x1FCC, .end = 0x1FCC, .delta = -9 },     .{ .start = 0x1FD8, .end = 0x1FD9, .delta = -8 },
    .{ .start = 0x1FDA, .end = 0x1FDB, .delta = -100 },   .{ .start = 0x1FE8, .end = 0x1FE9, .delta = -8 },
    .{ .start = 0x1FEA, .end = 0x1FEB, .delta = -112 },   .{ .start = 0x1FEC, .end = 0x1FEC, .delta = -7 },
    .{ .start = 0x1FF8, .end = 0x1FF9, .delta = -128 },   .{ .start = 0x1FFA, .end = 0x1FFB, .delta = -126 },
    .{ .start = 0x1FFC, .end = 0x1FFC, .delta = -9 },     .{ .start = 0x2126, .end = 0x2126, .delta = -7517 },
    .{ .start = 0x212A, .end = 0x212A, .delta = -8383 },  .{ .start = 0x212B, .end = 0x212B, .delta = -8262 },
    .{ .start = 0x2132, .end = 0x2132, .delta = 28 },     .{ .start = 0x2160, .end = 0x216F, .delta = 16 },
    .{ .start = 0x2183, .end = 0x2183, .delta = 1 },      .{ .start = 0x24B6, .end = 0x24CF, .delta = 26 },
    .{ .start = 0x2C00, .end = 0x2C2F, .delta = 48 },     .{ .start = 0x2C60, .end = 0x2C60, .delta = 1 },
    .{ .start = 0x2C62, .end = 0x2C62, .delta = -10743 }, .{ .start = 0x2C63, .end = 0x2C63, .delta = -3814 },
    .{ .start = 0x2C64, .end = 0x2C64, .delta = -10727 }, .{ .start = 0x2C67, .end = 0x2C67, .delta = 1 },
    .{ .start = 0x2C69, .end = 0x2C69, .delta = 1 },      .{ .start = 0x2C6B, .end = 0x2C6B, .delta = 1 },
    .{ .start = 0x2C6D, .end = 0x2C6D, .delta = -10780 }, .{ .start = 0x2C6E, .end = 0x2C6E, .delta = -10749 },
    .{ .start = 0x2C6F, .end = 0x2C6F, .delta = -10783 }, .{ .start = 0x2C70, .end = 0x2C70, .delta = -10782 },
    .{ .start = 0x2C72, .end = 0x2C72, .delta = 1 },      .{ .start = 0x2C75, .end = 0x2C75, .delta = 1 },
    .{ .start = 0x2C7E, .end = 0x2C7F, .delta = -10815 }, .{ .start = 0x2C80, .end = 0x2C80, .delta = 1 },
    .{ .start = 0x2C82, .end = 0x2C82, .delta = 1 },      .{ .start = 0x2C84, .end = 0x2C84, .delta = 1 },
    .{ .start = 0x2C86, .end = 0x2C86, .delta = 1 },      .{ .start = 0x2C88, .end = 0x2C88, .delta = 1 },
    .{ .start = 0x2C8A, .end = 0x2C8A, .delta = 1 },      .{ .start = 0x2C8C, .end = 0x2C8C, .delta = 1 },
    .{ .start = 0x2C8E, .end = 0x2C8E, .delta = 1 },      .{ .start = 0x2C90, .end = 0x2C90, .delta = 1 },
    .{ .start = 0x2C92, .end = 0x2C92, .delta = 1 },      .{ .start = 0x2C94, .end = 0x2C94, .delta = 1 },
    .{ .start = 0x2C96, .end = 0x2C96, .delta = 1 },      .{ .start = 0x2C98, .end = 0x2C98, .delta = 1 },
    .{ .start = 0x2C9A, .end = 0x2C9A, .delta = 1 },      .{ .start = 0x2C9C, .end = 0x2C9C, .delta = 1 },
    .{ .start = 0x2C9E, .end = 0x2C9E, .delta = 1 },      .{ .start = 0x2CA0, .end = 0x2CA0, .delta = 1 },
    .{ .start = 0x2CA2, .end = 0x2CA2, .delta = 1 },      .{ .start = 0x2CA4, .end = 0x2CA4, .delta = 1 },
    .{ .start = 0x2CA6, .end = 0x2CA6, .delta = 1 },      .{ .start = 0x2CA8, .end = 0x2CA8, .delta = 1 },
    .{ .start = 0x2CAA, .end = 0x2CAA, .delta = 1 },      .{ .start = 0x2CAC, .end = 0x2CAC, .delta = 1 },
    .{ .start = 0x2CAE, .end = 0x2CAE, .delta = 1 },      .{ .start = 0x2CB0, .end = 0x2CB0, .delta = 1 },
    .{ .start = 0x2CB2, .end = 0x2CB2, .delta = 1 },      .{ .start = 0x2CB4, .end = 0x2CB4, .delta = 1 },
    .{ .start = 0x2CB6, .end = 0x2CB6, .delta = 1 },      .{ .start = 0x2CB8, .end = 0x2CB8, .delta = 1 },
    .{ .start = 0x2CBA, .end = 0x2CBA, .delta = 1 },      .{ .start = 0x2CBC, .end = 0x2CBC, .delta = 1 },
    .{ .start = 0x2CBE, .end = 0x2CBE, .delta = 1 },      .{ .start = 0x2CC0, .end = 0x2CC0, .delta = 1 },
    .{ .start = 0x2CC2, .end = 0x2CC2, .delta = 1 },      .{ .start = 0x2CC4, .end = 0x2CC4, .delta = 1 },
    .{ .start = 0x2CC6, .end = 0x2CC6, .delta = 1 },      .{ .start = 0x2CC8, .end = 0x2CC8, .delta = 1 },
    .{ .start = 0x2CCA, .end = 0x2CCA, .delta = 1 },      .{ .start = 0x2CCC, .end = 0x2CCC, .delta = 1 },
    .{ .start = 0x2CCE, .end = 0x2CCE, .delta = 1 },      .{ .start = 0x2CD0, .end = 0x2CD0, .delta = 1 },
    .{ .start = 0x2CD2, .end = 0x2CD2, .delta = 1 },      .{ .start = 0x2CD4, .end = 0x2CD4, .delta = 1 },
    .{ .start = 0x2CD6, .end = 0x2CD6, .delta = 1 },      .{ .start = 0x2CD8, .end = 0x2CD8, .delta = 1 },
    .{ .start = 0x2CDA, .end = 0x2CDA, .delta = 1 },      .{ .start = 0x2CDC, .end = 0x2CDC, .delta = 1 },
    .{ .start = 0x2CDE, .end = 0x2CDE, .delta = 1 },      .{ .start = 0x2CE0, .end = 0x2CE0, .delta = 1 },
    .{ .start = 0x2CE2, .end = 0x2CE2, .delta = 1 },      .{ .start = 0x2CEB, .end = 0x2CEB, .delta = 1 },
    .{ .start = 0x2CED, .end = 0x2CED, .delta = 1 },      .{ .start = 0x2CF2, .end = 0x2CF2, .delta = 1 },
    .{ .start = 0xA640, .end = 0xA640, .delta = 1 },      .{ .start = 0xA642, .end = 0xA642, .delta = 1 },
    .{ .start = 0xA644, .end = 0xA644, .delta = 1 },      .{ .start = 0xA646, .end = 0xA646, .delta = 1 },
    .{ .start = 0xA648, .end = 0xA648, .delta = 1 },      .{ .start = 0xA64A, .end = 0xA64A, .delta = 1 },
    .{ .start = 0xA64C, .end = 0xA64C, .delta = 1 },      .{ .start = 0xA64E, .end = 0xA64E, .delta = 1 },
    .{ .start = 0xA650, .end = 0xA650, .delta = 1 },      .{ .start = 0xA652, .end = 0xA652, .delta = 1 },
    .{ .start = 0xA654, .end = 0xA654, .delta = 1 },      .{ .start = 0xA656, .end = 0xA656, .delta = 1 },
    .{ .start = 0xA658, .end = 0xA658, .delta = 1 },      .{ .start = 0xA65A, .end = 0xA65A, .delta = 1 },
    .{ .start = 0xA65C, .end = 0xA65C, .delta = 1 },      .{ .start = 0xA65E, .end = 0xA65E, .delta = 1 },
    .{ .start = 0xA660, .end = 0xA660, .delta = 1 },      .{ .start = 0xA662, .end = 0xA662, .delta = 1 },
    .{ .start = 0xA664, .end = 0xA664, .delta = 1 },      .{ .start = 0xA666, .end = 0xA666, .delta = 1 },
    .{ .start = 0xA668, .end = 0xA668, .delta = 1 },      .{ .start = 0xA66A, .end = 0xA66A, .delta = 1 },
    .{ .start = 0xA66C, .end = 0xA66C, .delta = 1 },      .{ .start = 0xA680, .end = 0xA680, .delta = 1 },
    .{ .start = 0xA682, .end = 0xA682, .delta = 1 },      .{ .start = 0xA684, .end = 0xA684, .delta = 1 },
    .{ .start = 0xA686, .end = 0xA686, .delta = 1 },      .{ .start = 0xA688, .end = 0xA688, .delta = 1 },
    .{ .start = 0xA68A, .end = 0xA68A, .delta = 1 },      .{ .start = 0xA68C, .end = 0xA68C, .delta = 1 },
    .{ .start = 0xA68E, .end = 0xA68E, .delta = 1 },      .{ .start = 0xA690, .end = 0xA690, .delta = 1 },
    .{ .start = 0xA692, .end = 0xA692, .delta = 1 },      .{ .start = 0xA694, .end = 0xA694, .delta = 1 },
    .{ .start = 0xA696, .end = 0xA696, .delta = 1 },      .{ .start = 0xA698, .end = 0xA698, .delta = 1 },
    .{ .start = 0xA69A, .end = 0xA69A, .delta = 1 },      .{ .start = 0xA722, .end = 0xA722, .delta = 1 },
    .{ .start = 0xA724, .end = 0xA724, .delta = 1 },      .{ .start = 0xA726, .end = 0xA726, .delta = 1 },
    .{ .start = 0xA728, .end = 0xA728, .delta = 1 },      .{ .start = 0xA72A, .end = 0xA72A, .delta = 1 },
    .{ .start = 0xA72C, .end = 0xA72C, .delta = 1 },      .{ .start = 0xA72E, .end = 0xA72E, .delta = 1 },
    .{ .start = 0xA732, .end = 0xA732, .delta = 1 },      .{ .start = 0xA734, .end = 0xA734, .delta = 1 },
    .{ .start = 0xA736, .end = 0xA736, .delta = 1 },      .{ .start = 0xA738, .end = 0xA738, .delta = 1 },
    .{ .start = 0xA73A, .end = 0xA73A, .delta = 1 },      .{ .start = 0xA73C, .end = 0xA73C, .delta = 1 },
    .{ .start = 0xA73E, .end = 0xA73E, .delta = 1 },      .{ .start = 0xA740, .end = 0xA740, .delta = 1 },
    .{ .start = 0xA742, .end = 0xA742, .delta = 1 },      .{ .start = 0xA744, .end = 0xA744, .delta = 1 },
    .{ .start = 0xA746, .end = 0xA746, .delta = 1 },      .{ .start = 0xA748, .end = 0xA748, .delta = 1 },
    .{ .start = 0xA74A, .end = 0xA74A, .delta = 1 },      .{ .start = 0xA74C, .end = 0xA74C, .delta = 1 },
    .{ .start = 0xA74E, .end = 0xA74E, .delta = 1 },      .{ .start = 0xA750, .end = 0xA750, .delta = 1 },
    .{ .start = 0xA752, .end = 0xA752, .delta = 1 },      .{ .start = 0xA754, .end = 0xA754, .delta = 1 },
    .{ .start = 0xA756, .end = 0xA756, .delta = 1 },      .{ .start = 0xA758, .end = 0xA758, .delta = 1 },
    .{ .start = 0xA75A, .end = 0xA75A, .delta = 1 },      .{ .start = 0xA75C, .end = 0xA75C, .delta = 1 },
    .{ .start = 0xA75E, .end = 0xA75E, .delta = 1 },      .{ .start = 0xA760, .end = 0xA760, .delta = 1 },
    .{ .start = 0xA762, .end = 0xA762, .delta = 1 },      .{ .start = 0xA764, .end = 0xA764, .delta = 1 },
    .{ .start = 0xA766, .end = 0xA766, .delta = 1 },      .{ .start = 0xA768, .end = 0xA768, .delta = 1 },
    .{ .start = 0xA76A, .end = 0xA76A, .delta = 1 },      .{ .start = 0xA76C, .end = 0xA76C, .delta = 1 },
    .{ .start = 0xA76E, .end = 0xA76E, .delta = 1 },      .{ .start = 0xA779, .end = 0xA779, .delta = 1 },
    .{ .start = 0xA77B, .end = 0xA77B, .delta = 1 },      .{ .start = 0xA77D, .end = 0xA77D, .delta = -35332 },
    .{ .start = 0xA77E, .end = 0xA77E, .delta = 1 },      .{ .start = 0xA780, .end = 0xA780, .delta = 1 },
    .{ .start = 0xA782, .end = 0xA782, .delta = 1 },      .{ .start = 0xA784, .end = 0xA784, .delta = 1 },
    .{ .start = 0xA786, .end = 0xA786, .delta = 1 },      .{ .start = 0xA78B, .end = 0xA78B, .delta = 1 },
    .{ .start = 0xA78D, .end = 0xA78D, .delta = -42280 }, .{ .start = 0xA790, .end = 0xA790, .delta = 1 },
    .{ .start = 0xA792, .end = 0xA792, .delta = 1 },      .{ .start = 0xA796, .end = 0xA796, .delta = 1 },
    .{ .start = 0xA798, .end = 0xA798, .delta = 1 },      .{ .start = 0xA79A, .end = 0xA79A, .delta = 1 },
    .{ .start = 0xA79C, .end = 0xA79C, .delta = 1 },      .{ .start = 0xA79E, .end = 0xA79E, .delta = 1 },
    .{ .start = 0xA7A0, .end = 0xA7A0, .delta = 1 },      .{ .start = 0xA7A2, .end = 0xA7A2, .delta = 1 },
    .{ .start = 0xA7A4, .end = 0xA7A4, .delta = 1 },      .{ .start = 0xA7A6, .end = 0xA7A6, .delta = 1 },
    .{ .start = 0xA7A8, .end = 0xA7A8, .delta = 1 },      .{ .start = 0xA7AA, .end = 0xA7AA, .delta = -42308 },
    .{ .start = 0xA7AB, .end = 0xA7AB, .delta = -42319 }, .{ .start = 0xA7AC, .end = 0xA7AC, .delta = -42315 },
    .{ .start = 0xA7AD, .end = 0xA7AD, .delta = -42305 }, .{ .start = 0xA7AE, .end = 0xA7AE, .delta = -42308 },
    .{ .start = 0xA7B0, .end = 0xA7B0, .delta = -42258 }, .{ .start = 0xA7B1, .end = 0xA7B1, .delta = -42282 },
    .{ .start = 0xA7B2, .end = 0xA7B2, .delta = -42261 }, .{ .start = 0xA7B3, .end = 0xA7B3, .delta = 928 },
    .{ .start = 0xA7B4, .end = 0xA7B4, .delta = 1 },      .{ .start = 0xA7B6, .end = 0xA7B6, .delta = 1 },
    .{ .start = 0xA7B8, .end = 0xA7B8, .delta = 1 },      .{ .start = 0xA7BA, .end = 0xA7BA, .delta = 1 },
    .{ .start = 0xA7BC, .end = 0xA7BC, .delta = 1 },      .{ .start = 0xA7BE, .end = 0xA7BE, .delta = 1 },
    .{ .start = 0xA7C0, .end = 0xA7C0, .delta = 1 },      .{ .start = 0xA7C2, .end = 0xA7C2, .delta = 1 },
    .{ .start = 0xA7C4, .end = 0xA7C4, .delta = -48 },    .{ .start = 0xA7C5, .end = 0xA7C5, .delta = -42307 },
    .{ .start = 0xA7C6, .end = 0xA7C6, .delta = -35384 }, .{ .start = 0xA7C7, .end = 0xA7C7, .delta = 1 },
    .{ .start = 0xA7C9, .end = 0xA7C9, .delta = 1 },      .{ .start = 0xA7CB, .end = 0xA7CB, .delta = -42343 },
    .{ .start = 0xA7CC, .end = 0xA7CC, .delta = 1 },      .{ .start = 0xA7CE, .end = 0xA7CE, .delta = 1 },
    .{ .start = 0xA7D0, .end = 0xA7D0, .delta = 1 },      .{ .start = 0xA7D2, .end = 0xA7D2, .delta = 1 },
    .{ .start = 0xA7D4, .end = 0xA7D4, .delta = 1 },      .{ .start = 0xA7D6, .end = 0xA7D6, .delta = 1 },
    .{ .start = 0xA7D8, .end = 0xA7D8, .delta = 1 },      .{ .start = 0xA7DA, .end = 0xA7DA, .delta = 1 },
    .{ .start = 0xA7DC, .end = 0xA7DC, .delta = -42561 }, .{ .start = 0xA7F5, .end = 0xA7F5, .delta = 1 },
    .{ .start = 0xFF21, .end = 0xFF3A, .delta = 32 },     .{ .start = 0x10400, .end = 0x10427, .delta = 40 },
    .{ .start = 0x104B0, .end = 0x104D3, .delta = 40 },   .{ .start = 0x10570, .end = 0x1057A, .delta = 39 },
    .{ .start = 0x1057C, .end = 0x1058A, .delta = 39 },   .{ .start = 0x1058C, .end = 0x10592, .delta = 39 },
    .{ .start = 0x10594, .end = 0x10595, .delta = 39 },   .{ .start = 0x10C80, .end = 0x10CB2, .delta = 64 },
    .{ .start = 0x10D50, .end = 0x10D65, .delta = 32 },   .{ .start = 0x118A0, .end = 0x118BF, .delta = 32 },
    .{ .start = 0x16E40, .end = 0x16E5F, .delta = 32 },   .{ .start = 0x16EA0, .end = 0x16EB8, .delta = 27 },
    .{ .start = 0x1E900, .end = 0x1E921, .delta = 34 },
};

test "slugify: lowercases, strips punctuation and keeps non-ASCII" {
    const allocator = std.testing.allocator;
    const ready = try slugify(allocator, "  Hello, World!  ");
    defer allocator.free(ready);
    try std.testing.expectEqualStrings("hello-world", ready);

    const cjk = try slugify(allocator, "入门 Guide");
    defer allocator.free(cjk);
    try std.testing.expectEqualStrings("入门-guide", cjk);
}

test "slugify: GitHub unicode lowercase, accents and punctuation" {
    const allocator = std.testing.allocator;

    const accented = try slugify(allocator, "Indentação");
    defer allocator.free(accented);
    try std.testing.expectEqualStrings("indentação", accented);

    const cyrillic = try slugify(allocator, "Инструкция - Делай Раз, Делай Два");
    defer allocator.free(cyrillic);
    try std.testing.expectEqualStrings("инструкция---делай-раз-делай-два", cyrillic);

    const greek = try slugify(allocator, "ΣΟΦΟ");
    defer allocator.free(greek);
    try std.testing.expectEqualStrings("σοφο", greek);

    const latin = try slugify(allocator, "ÀÉÎÕÜ");
    defer allocator.free(latin);
    try std.testing.expectEqualStrings("àéîõü", latin);
}

test "slugify: emoji and symbol ranges are removed" {
    const allocator = std.testing.allocator;
    const emoji = try slugify(allocator, "😀 a 😀 b 😀");
    defer allocator.free(emoji);
    try std.testing.expectEqualStrings("-a--b-", emoji);

    const symbols = try slugify(allocator, "a — b © c");
    defer allocator.free(symbols);
    try std.testing.expectEqualStrings("a--b--c", symbols);
}

test "slugify: duplicate headings get numeric suffixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var builder = SlugBuilder.init(arena.allocator());

    const first = try builder.add("Usage");
    const second = try builder.add("Usage");
    const third = try builder.add("usage");
    try std.testing.expectEqualStrings("usage", first);
    try std.testing.expectEqualStrings("usage-1", second);
    try std.testing.expectEqualStrings("usage-2", third);
}

test "slugify: fragments normalize case and leading hash" {
    const allocator = std.testing.allocator;
    const value = try normalizeFragment(allocator, "#My-Section");
    defer allocator.free(value);
    try std.testing.expectEqualStrings("my-section", value);

    const cyrillic = try normalizeFragment(allocator, "#Заголовок");
    defer allocator.free(cyrillic);
    try std.testing.expectEqualStrings("заголовок", cyrillic);
}

test "slugify: equals is unicode case-insensitive" {
    try std.testing.expect(eqlIgnoreCase("Заголовок", "заголовок"));
    try std.testing.expect(eqlIgnoreCase("A_B-C", "a_b-c"));
    try std.testing.expect(!eqlIgnoreCase("a", "b"));
}
