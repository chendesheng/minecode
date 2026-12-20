// Port of `src/vs/editor/common/core/misc/eolCounter.ts`.
const std = @import("std");

pub const EOL = enum(u8) {
    CRLF,
    LF,
};

const Unknown = 0;
const Invalid = 3;
const LF = 1;
const CRLF = 2;

pub const StringEOL = enum(u2) {
    Unknown = Unknown,
    Invalid = Invalid,
    LF = LF,
    CRLF = CRLF,
};

pub const CountEOLResult = struct {
    eolCount: usize,
    firstLineLength: usize,
    lastLineLength: usize,
    eol: StringEOL,
};

pub fn countEOL(text: []const u8) CountEOLResult {
    var eolCount: usize = 0;
    var firstLineLength: usize = 0;
    var lastLineStart: usize = 0;
    var eol: u2 = Unknown;

    var i: usize = 0;
    const len = text.len;
    const Vec = @Vector(16, u8);
    const cr_vec: Vec = @splat('\r');
    const lf_vec: Vec = @splat('\n');

    while (i < len) {
        if (i + 16 <= len) {
            const chunk: Vec = text[i..][0..16].*;
            const mask: u16 = @bitCast((chunk == cr_vec) | (chunk == lf_vec));
            if (mask == 0) {
                i += 16;
                continue;
            }
            i += @ctz(mask);
        }

        const chr = text[i];
        if (chr == '\r') {
            if (eolCount == 0) {
                firstLineLength = i;
            }
            eolCount += 1;
            if (i + 1 < len and text[i + 1] == '\n') {
                // \r\n... case
                eol |= CRLF;
                i += 2; // skip \r\n
            } else {
                // \r... case
                eol |= Invalid;
                i += 1;
            }
            lastLineStart = i;
        } else if (chr == '\n') {
            // \n... case
            eol |= LF;
            if (eolCount == 0) {
                firstLineLength = i;
            }
            eolCount += 1;
            i += 1;
            lastLineStart = i;
        } else {
            i += 1;
        }
    }

    if (eolCount == 0) {
        firstLineLength = len;
    }

    return CountEOLResult{
        .eolCount = eolCount,
        .firstLineLength = firstLineLength,
        .lastLineLength = len - lastLineStart,
        .eol = @fromBackingInt(@intCast(eol)),
    };
}

test "countEOL" {
    const result = countEOL("Hello\nWorld\n");
    try std.testing.expectEqual(2, result.eolCount);
    try std.testing.expectEqual(5, result.firstLineLength);
    try std.testing.expectEqual(0, result.lastLineLength);
    try std.testing.expectEqual(.LF, result.eol);

    const long = "0123456789abcdef\r\n0123456789abcdef012345\r\nend";
    const r2 = countEOL(long);
    try std.testing.expectEqual(@as(usize, 2), r2.eolCount);
    try std.testing.expectEqual(@as(usize, 16), r2.firstLineLength);
    try std.testing.expectEqual(@as(usize, 3), r2.lastLineLength);
    try std.testing.expectEqual(StringEOL.CRLF, r2.eol);
}

pub fn eolToString(eol: EOL) []const u8 {
    if (eol == .CRLF) {
        return "\r\n";
    } else {
        return "\n";
    }
}

/// Replaces all `\r\n`, `\r`, and `\n` line endings in `target` with `eol` in
/// linear O(N) time and in-place (at most one buffer growth for `.CRLF`, zero
/// allocations for `.LF`).
pub fn replaceEOL(list_allocator: std.mem.Allocator, target: *std.ArrayList(u8), eol: EOL) !void {
    const old_len = target.items.len;
    if (old_len == 0) return;

    switch (eol) {
        .LF => {
            const items = target.items;
            const first_cr = std.mem.findScalar(u8, items, '\r') orelse return;
            var read: usize = first_cr;
            var write: usize = first_cr;
            while (read < old_len) {
                if (items[read] == '\r') {
                    items[write] = '\n';
                    write += 1;
                    read += if (read + 1 < old_len and items[read + 1] == '\n') 2 else 1;
                } else {
                    const next_cr = std.mem.findScalarPos(u8, items, read, '\r') orelse {
                        const tail = old_len - read;
                        std.mem.copyForwards(u8, items[write .. write + tail], items[read..old_len]);
                        write += tail;
                        break;
                    };
                    const span = next_cr - read;
                    std.mem.copyForwards(u8, items[write .. write + span], items[read..next_cr]);
                    write += span;
                    read = next_cr;
                }
            }
            target.items.len = write;
        },
        .CRLF => {
            // Count bare `\r` and bare `\n` that each expand by 1 byte.
            var extra: usize = 0;
            const Vec = @Vector(16, u8);
            const cr_vec: Vec = @splat('\r');
            const lf_vec: Vec = @splat('\n');
            {
                const items = target.items;
                var i: usize = 0;
                while (i < old_len) {
                    if (i + 16 <= old_len) {
                        const chunk: Vec = items[i..][0..16].*;
                        const mask: u16 = @bitCast((chunk == cr_vec) | (chunk == lf_vec));
                        if (mask == 0) {
                            i += 16;
                            continue;
                        }
                        i += @ctz(mask);
                    }
                    const ch = items[i];
                    if (ch == '\r') {
                        if (i + 1 < old_len and items[i + 1] == '\n') {
                            i += 2;
                        } else {
                            extra += 1;
                            i += 1;
                        }
                    } else if (ch == '\n') {
                        extra += 1;
                        i += 1;
                    } else {
                        i += 1;
                    }
                }
            }
            if (extra == 0) return;

            const new_len = old_len + extra;
            try target.ensureTotalCapacity(list_allocator, new_len);
            target.items.len = new_len;
            const items = target.items;

            var r: usize = old_len;
            var w: usize = new_len;
            while (r > 0 and w > r) {
                r -= 1;
                const ch = items[r];
                if (ch == '\n') {
                    if (r > 0 and items[r - 1] == '\r') {
                        r -= 1;
                        w -= 2;
                        items[w] = '\r';
                        items[w + 1] = '\n';
                    } else {
                        w -= 2;
                        items[w] = '\r';
                        items[w + 1] = '\n';
                    }
                } else if (ch == '\r') {
                    w -= 2;
                    items[w] = '\r';
                    items[w + 1] = '\n';
                } else {
                    w -= 1;
                    items[w] = ch;
                }
            }
            std.debug.assert(w == r);
        },
    }
}

test "replaceEOL handles LF, CRLF, CR, mixed, and no-op buffers" {
    const allocator = std.testing.allocator;
    const Case = struct { input: []const u8, eol: EOL, expected: []const u8 };
    const cases = [_]Case{
        .{ .input = "", .eol = .LF, .expected = "" },
        .{ .input = "", .eol = .CRLF, .expected = "" },
        .{ .input = "abc", .eol = .LF, .expected = "abc" },
        .{ .input = "abc", .eol = .CRLF, .expected = "abc" },
        .{ .input = "a\nb\nc", .eol = .LF, .expected = "a\nb\nc" },
        .{ .input = "a\r\nb\r\nc", .eol = .CRLF, .expected = "a\r\nb\r\nc" },
        .{ .input = "a\nb\rc\r\nd", .eol = .LF, .expected = "a\nb\nc\nd" },
        .{ .input = "a\nb\rc\r\nd", .eol = .CRLF, .expected = "a\r\nb\r\nc\r\nd" },
        .{ .input = "\r\r\n\n\r", .eol = .LF, .expected = "\n\n\n\n" },
        .{ .input = "\r\r\n\n\r", .eol = .CRLF, .expected = "\r\n\r\n\r\n\r\n" },
        .{ .input = "0123456789abcdef\n0123456789abcdef\r\n0123456789abcdef\r", .eol = .CRLF, .expected = "0123456789abcdef\r\n0123456789abcdef\r\n0123456789abcdef\r\n" },
        .{ .input = "0123456789abcdef\r\n0123456789abcdef\r0123456789abcdef\n", .eol = .LF, .expected = "0123456789abcdef\n0123456789abcdef\n0123456789abcdef\n" },
    };
    for (cases) |c| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendSlice(allocator, c.input);
        try replaceEOL(allocator, &buf, c.eol);
        try std.testing.expectEqualStrings(c.expected, buf.items);
    }
}
