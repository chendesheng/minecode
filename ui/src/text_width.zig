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

const std = @import("std");
const c = @import("libwcwidth");

/// Display columns of one codepoint in isolation: 0, 1 or 2.
///
/// A non-printable control character is not a cell and measures zero; callers
/// that need to distinguish controls from zero-width combiners inspect the
/// codepoint first. Prefer `Iterator` for text.
pub fn codepoint(cp: u21) u2 {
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

/// Sequential cluster iterator over a borrowed UTF-8 buffer.
///
/// The underlying libwcwidth iterator pre-decodes the buffer once, so callers
/// should create one iterator per text run instead of one per cluster. The
/// iterator allocates; `iterator` returns null when that allocation fails.
pub const Iterator = struct {
    raw: ?*c.wcwidth_grapheme_iter_t,
    text: []const u8,

    pub fn next(self: *Iterator) ?Cluster {
        const raw = self.raw orelse return null;
        var length: usize = 0;
        const pointer = c.wcwidth_grapheme_next(raw, &length) orelse return null;
        const start = @intFromPtr(pointer) - @intFromPtr(self.text.ptr);
        const bytes = self.text[start .. start + length];
        const width = c.wcswidth_u8(pointer, length, 1);
        return .{
            .bytes = bytes,
            .columns = if (width <= 0) 0 else @intCast(@min(width, 2)),
        };
    }

    pub fn deinit(self: *Iterator) void {
        if (self.raw) |raw| c.wcwidth_grapheme_iter_free(raw);
        self.raw = null;
    }
};

/// Creates a cluster iterator over `text`; null when the allocation fails.
pub fn iterator(bytes: []const u8) ?Iterator {
    if (bytes.len == 0) return .{ .raw = null, .text = bytes };
    const raw = c.wcwidth_grapheme_iter_new(bytes.ptr, bytes.len) orelse return null;
    return .{ .raw = raw, .text = bytes };
}

/// Whether `text` contains a non-ASCII byte; the renderer paints ASCII runs
/// with allocation-free fast paths.
pub fn hasNonAscii(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte >= 0x80) return true;
    }
    return false;
}
