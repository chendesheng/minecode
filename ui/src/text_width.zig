//! Terminal cell-width measurement over the vendored libwcwidth C11 library.
//!
//! libwcwidth implements the `wcwidth` reference policy: East Asian Wide and
//! Fullwidth scalars occupy two columns, East Asian ambiguous scalars stay
//! narrow (the default the library exposes), combining and format scalars add
//! no column, and printable scalars occupy one. Its `wcswidth` and grapheme
//! iterator fold multi-codepoint clusters (combining sequences, variation
//! selectors, regional-indicator flags and emoji ZWJ sequences) into one
//! terminal glyph, which is the width the renderer needs.
//!
//! The library is compiled from `ui/third_party/libwcwidth` and translated
//! into the `libwcwidth` module by `ui/build.zig`; nothing here owns Unicode
//! data. Callers that work with UTF-8 text should iterate clusters, not sum
//! `codepoint` over scalar values: a cluster's width is not the sum of its
//! scalars' isolated widths.
//!
//! Icon controls reserve their own width through `iconWidth`. Nerd Fonts and
//! Codicons map icon artwork to private-use scalars and the patched fonts draw
//! those glyphs at their em size (two terminal cells), but libwcwidth has no
//! font metrics and reports the ambiguous scalar as one. General text keeps
//! the reference policy; only `iconWidth` and `ui.Icon` widen private use.

const std = @import("std");
const c = @import("libwcwidth");

/// Display columns of one codepoint in isolation: 0, 1 or 2.
///
/// A non-printable control character is not a cell and measures zero; callers
/// that need to distinguish controls from zero-width combiners inspect the
/// codepoint first. Prefer `Iterator` for text.
pub fn codepoint(cp: u21) u2 {
    if (cp < 0x80) return @intFromBool(cp >= 0x20 and cp < 0x7f);
    const width = c.wcwidth_u32(cp, 1);
    if (width <= 0) return 0;
    return @intCast(@min(width, 2));
}

/// Display columns of `text`, grapheme-cluster aware.
///
/// Control characters and terminal sequences are parsed like the reference
/// `width()` function: tabs advance to the configured tab stop and cursor
/// movement is tracked, so plain labels measure exactly their visible cells.
pub fn text(bytes: []const u8) usize {
    return textWithTabSize(bytes, 8);
}

/// `text` with an explicit tab size for the control-sequence parser.
pub fn textWithTabSize(bytes: []const u8, tab_size: usize) usize {
    if (bytes.len == 0) return 0;
    // Printable ASCII is always one cell per byte. Controls still need the
    // terminal sequence parser, and Unicode still needs cluster measurement.
    for (bytes) |byte| {
        if (byte < 0x20 or byte >= 0x7f) break;
    } else return bytes.len;
    var options = c.WCWIDTH_WIDTH_OPTS_DEFAULT;
    options.tabsize = @intCast(@max(tab_size, 1));
    const width = c.wcwidth_width_u8(bytes.ptr, bytes.len, c.WCWIDTH_PARSE, &options, null);
    if (width <= 0) return 0;
    return @intCast(width);
}

/// One extended grapheme cluster of a text run.
pub const Cluster = struct {
    /// The cluster's original UTF-8 bytes.
    bytes: []const u8,
    /// Terminal columns: 0, 1 or 2.
    columns: u2,
};

/// Sequential cluster iterator over a borrowed UTF-8 buffer. Adjacent
/// printable ASCII characters always have a grapheme boundary between them.
/// Only pass the intervening Unicode and control-character spans to libwcwidth.
pub const Iterator = struct {
    raw: ?*c.wcwidth_grapheme_iter_t = null,
    remaining: []const u8,

    /// Take printable ASCII whose individual grapheme boundaries are known.
    /// Keep the last byte before Unicode or a control in the next cluster.
    pub fn takeAsciiRun(self: *Iterator) []const u8 {
        if (self.raw != null) return &.{};
        const bytes = self.remaining;
        var end: usize = 0;
        while (end < bytes.len and printableAscii(bytes[end])) : (end += 1) {}
        if (end < bytes.len) end -|= 1;
        self.remaining = bytes[end..];
        return bytes[0..end];
    }

    pub fn next(self: *Iterator) error{OutOfMemory}!?Cluster {
        if (self.raw) |raw| {
            var length: usize = 0;
            if (c.wcwidth_grapheme_next(raw, &length)) |pointer| {
                const bytes = pointer[0..length];
                const columns = clusterColumns(bytes);
                if (@intFromPtr(pointer) + length == @intFromPtr(self.remaining.ptr)) {
                    c.wcwidth_grapheme_iter_free(raw);
                    self.raw = null;
                }
                return .{ .bytes = bytes, .columns = columns };
            }
            c.wcwidth_grapheme_iter_free(raw);
            self.raw = null;
        }
        const bytes = self.remaining;
        if (bytes.len == 0) return null;

        if (printableAscii(bytes[0]) and (bytes.len == 1 or printableAscii(bytes[1]))) {
            self.remaining = bytes[1..];
            return .{ .bytes = bytes[0..1], .columns = 1 };
        }

        // Leave both sides of every cut at a known grapheme boundary. In
        // particular, the first ASCII byte after Unicode and the last ASCII
        // byte before Unicode must participate in library segmentation.
        var end: usize = 1;
        while (end < bytes.len and !(printableAscii(bytes[end - 1]) and printableAscii(bytes[end]))) : (end += 1) {}
        self.raw = c.wcwidth_grapheme_iter_new(bytes.ptr, end) orelse return error.OutOfMemory;
        self.remaining = bytes[end..];
        return self.next();
    }

    pub fn deinit(self: *Iterator) void {
        if (self.raw) |raw| c.wcwidth_grapheme_iter_free(raw);
        self.raw = null;
        self.remaining = &.{};
    }
};

fn printableAscii(byte: u8) bool {
    return byte >= 0x20 and byte < 0x7f;
}

/// Whether `cp` is in a Unicode private-use area.
///
/// These scalars carry Nerd Font/Codicon artwork, painted at the glyph's em
/// size; an icon control reserves two cells for them.
pub fn isPrivateUse(cp: u21) bool {
    return (cp >= 0xE000 and cp <= 0xF8FF) or
        (cp >= 0xF0000 and cp <= 0xFFFFD) or
        (cp >= 0x100000 and cp <= 0x10FFFD);
}

/// Display columns an icon control reserves for `text`.
///
/// This is `text` with private-use clusters counted as two cells. The regular
/// `text` measurement keeps libwcwidth's policy because a terminal advances
/// text by the font's own cells; icon controls need the wider box to contain
/// the em-square artwork and its background.
pub fn iconWidth(bytes: []const u8) usize {
    const parsed = text(bytes);
    if (!hasPrivateUse(bytes)) return parsed;

    var extra: usize = 0;
    var clusters = iterator(bytes);
    defer clusters.deinit();
    while (clusters.next() catch return parsed) |cluster| {
        const cp = firstCodepoint(cluster.bytes) orelse continue;
        if (!isPrivateUse(cp)) continue;
        const cluster_width = c.wcswidth_u8(cluster.bytes.ptr, cluster.bytes.len, 1);
        extra += 2 -| @as(usize, @intCast(@max(cluster_width, 0)));
    }
    return parsed + extra;
}

/// Decodes the first scalar of `bytes`, or null when it is not valid UTF-8.
fn firstCodepoint(bytes: []const u8) ?u21 {
    if (bytes.len == 0) return null;
    if (bytes[0] < 0x80) return bytes[0];
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (length > bytes.len) return null;
    return std.unicode.utf8Decode(bytes[0..length]) catch null;
}

/// Whether `text` contains a private-use scalar.
fn hasPrivateUse(bytes: []const u8) bool {
    var index: usize = 0;
    while (index < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch {
            index += 1;
            continue;
        };
        if (index + length > bytes.len) return false;
        if (length > 1) {
            if (std.unicode.utf8Decode(bytes[index..][0..length]) catch null) |cp| {
                if (isPrivateUse(cp)) return true;
            }
        }
        index += length;
    }
    return false;
}

fn clusterColumns(bytes: []const u8) u2 {
    if (bytes.len == 1 and bytes[0] < 0x80) return codepoint(bytes[0]);
    if (bytes.len <= 4) {
        if (std.unicode.utf8ByteSequenceLength(bytes[0])) |scalar_length| {
            if (scalar_length == bytes.len) {
                if (std.unicode.utf8Decode(bytes)) |cp| return codepoint(cp) else |_| {}
            }
        } else |_| {}
    }
    const width = c.wcswidth_u8(bytes.ptr, bytes.len, 1);
    return if (width <= 0) 0 else @intCast(@min(width, 2));
}

pub fn iterator(bytes: []const u8) Iterator {
    return .{ .remaining = bytes };
}

/// Whether `text` contains a non-ASCII byte; the renderer paints ASCII runs
/// with allocation-free fast paths.
pub fn hasNonAscii(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte >= 0x80) return true;
    }
    return false;
}
