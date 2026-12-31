//! UTF-8 <-> UTF-16 conversion and index mapping helpers for CoreText and
//! `NSTextInputClient` (which index strings in UTF-16 code units while the
//! `ui` DOM stores UTF-8).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Converts UTF-8 bytes into an owned UTF-16 code unit slice.
/// Invalid UTF-8 bytes are replaced with U+FFFD so CoreText never fails.
pub fn utf8ToUtf16(allocator: Allocator, utf8: []const u8) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, utf8.len);

    var i: usize = 0;
    while (i < utf8.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            try out.append(allocator, 0xFFFD);
            i += 1;
            continue;
        };
        if (i + seq_len > utf8.len) {
            try out.append(allocator, 0xFFFD);
            break;
        }
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            try out.append(allocator, 0xFFFD);
            i += 1;
            continue;
        };
        if (cp <= 0xFFFF) {
            try out.append(allocator, @intCast(cp));
        } else {
            const adjusted = cp - 0x10000;
            try out.append(allocator, @intCast(0xD800 + (adjusted >> 10)));
            try out.append(allocator, @intCast(0xDC00 + (adjusted & 0x3FF)));
        }
        i += seq_len;
    }
    return out.toOwnedSlice(allocator);
}

/// Converts UTF-16 code units into an owned UTF-8 byte slice.
pub fn utf16ToUtf8(allocator: Allocator, utf16: []const u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, utf16.len);

    var i: usize = 0;
    while (i < utf16.len) {
        const unit = utf16[i];
        var cp: u21 = unit;
        if (unit >= 0xD800 and unit <= 0xDBFF and i + 1 < utf16.len) {
            const low = utf16[i + 1];
            if (low >= 0xDC00 and low <= 0xDFFF) {
                cp = 0x10000 + (@as(u21, unit - 0xD800) << 10) + @as(u21, low - 0xDC00);
                i += 2;
            } else {
                cp = 0xFFFD;
                i += 1;
            }
        } else if (unit >= 0xD800 and unit <= 0xDFFF) {
            cp = 0xFFFD;
            i += 1;
        } else {
            i += 1;
        }
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch 0;
        if (len > 0) try out.appendSlice(allocator, buf[0..len]);
    }
    return out.toOwnedSlice(allocator);
}

/// Maps a UTF-8 byte offset inside `utf8` to its UTF-16 code-unit offset.
pub fn utf8OffsetToUtf16(utf8: []const u8, byte_offset: usize) usize {
    const limit = @min(byte_offset, utf8.len);
    var i: usize = 0;
    var u16_pos: usize = 0;
    while (i < limit) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            u16_pos += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > limit) break;
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            u16_pos += 1;
            i += 1;
            continue;
        };
        u16_pos += if (cp > 0xFFFF) 2 else 1;
        i += seq_len;
    }
    return u16_pos;
}

/// Maps a UTF-16 code-unit offset back to a valid UTF-8 byte boundary in `utf8`.
/// Surrogate-pair midpoints snap to the start of the codepoint.
pub fn utf16OffsetToUtf8(utf8: []const u8, utf16_offset: usize) usize {
    var i: usize = 0;
    var u16_pos: usize = 0;
    while (i < utf8.len and u16_pos < utf16_offset) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            u16_pos += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > utf8.len) break;
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            u16_pos += 1;
            i += 1;
            continue;
        };
        const units: usize = if (cp > 0xFFFF) 2 else 1;
        if (u16_pos + units > utf16_offset) return i;
        u16_pos += units;
        i += seq_len;
    }
    return i;
}
