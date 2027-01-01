// Port of iconv-lite 0.7.0 encodings/{sbcs,dbcs}-codec.js for the legacy
// encodings in VS Code. iconv-lite/generate.cjs builds the tables
// ahead of time instead of constructing them on first use in JavaScript.
// The caller retains partial byte sequences across writes. Zig emits UTF-8
// directly, including when a split Big5-HKSCS code produces two scalars.
const std = @import("std");
const Writer = std.Io.Writer;
pub const tables = @import("tables.zig");
const data = @embedFile("tables.bin");
const Codec = tables.Codec;

const unassigned: i32 = -1;
const gb18030_code: i32 = -2;
const seq_start: i32 = -10;
const node_start: i32 = -1000;

fn word(index: usize) u32 {
    return std.mem.readInt(u32, data[index * 4 ..][0..4], .little);
}

fn lookup(base: usize, page: usize, byte: u8) i32 {
    const offset: usize = word(base + page);
    return @bitCast(word(offset + byte));
}

// GB18030 uses two sorted columns of (Unicode scalar, four-byte pointer).
// As in findIdx, find the largest range start <= value in the source column.
fn translate(value: usize, comptime from: enum { scalar, pointer }) usize {
    const field: usize = @backingInt(from);
    var lo: usize = 0;
    var hi: usize = tables.range_count;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (word(tables.range_start + 2 * mid + field) <= value) lo = mid else hi = mid;
    }
    const start = tables.range_start + 2 * lo;
    return word(start + (1 - field)) + (value - word(start + field));
}

pub fn appendScalar(out: *Writer, scalar: usize) !void {
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(@intCast(scalar), &buffer) catch return out.writeAll("�");
    try out.writeAll(buffer[0..len]);
}

/// Returns the number of consumed bytes. An incomplete trie path stays
/// with the caller until a later write or end(). Invalid input retries
/// every byte after the lead at the root, as in DBCSDecoder.write/end.
pub fn decode(bytes: []const u8, codec: Codec, final: bool, out: *Writer) !usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const start = i;
        var node: usize = 0;
        while (true) {
            if (i == bytes.len and !final) return start;
            const code = if (i < bytes.len) lookup(codec.decode, node, bytes[i]) else unassigned;
            if (code == unassigned) {
                try out.writeAll("�");
                i = start + 1;
                break;
            }
            i += 1;
            if (code >= 0) {
                try appendScalar(out, @intCast(code));
            } else if (code == gb18030_code) {
                const b = bytes[start..i];
                const pointer = @as(usize, b[0] - 0x81) * 12600 + @as(usize, b[1] - '0') * 1260 +
                    @as(usize, b[2] - 0x81) * 10 + (b[3] - '0');
                try appendScalar(out, translate(pointer, .pointer));
            } else if (code <= node_start) {
                node = @intCast(node_start - code);
                continue;
            } else {
                for (tables.sequences[@intCast(seq_start - code)]) |scalar| try appendScalar(out, scalar);
            }
            break;
        }
    }
    return i;
}

fn writeCode(out: *Writer, code: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, code, .big);
    const skip: usize = @min(3, @clz(code) / 8);
    try out.writeAll(bytes[skip..]);
}

/// DBCSEncoder.seqObj. Only Big5-HKSCS has sequence mappings among
/// the supported codecs. A standalone starter is emitted on end().
pub const Sequence = struct {
    starter: u21,
    fallback: u16,
};

pub fn encode(scalar: u21, codec: Codec, pending: *?Sequence, out: *Writer) !void {
    if (pending.*) |previous| {
        pending.* = null;
        for (tables.sequences, tables.sequence_codes) |seq, combined| {
            if (seq[0] == previous.starter and seq[1] == scalar) return writeCode(out, combined);
        }
        try writeCode(out, previous.fallback);
    }
    const page = scalar >> 8;
    const mapped = if (page < codec.page_count) lookup(codec.encode, page, @truncate(scalar)) else unassigned;
    if (mapped == unassigned) {
        if (codec.gb18030) {
            const pointer = translate(scalar, .scalar);
            return out.writeAll(&.{
                @intCast(0x81 + pointer / 12600),
                @intCast('0' + pointer / 1260 % 10),
                @intCast(0x81 + pointer / 10 % 126),
                @intCast('0' + pointer % 10),
            });
        }
        // SBCSEncoder substitutes once per UTF-16 code unit.
        if (codec.single_byte and scalar >= 0x10000) try out.writeByte('?');
        return out.writeByte('?');
    }
    // A packed four-byte code can also have its high bit set.
    if (mapped <= seq_start and mapped > node_start) {
        pending.* = .{ .starter = scalar, .fallback = tables.defaults[@intCast(seq_start - mapped)] };
        return;
    }
    try writeCode(out, @bitCast(mapped));
}

pub fn end(pending: ?Sequence, out: *Writer) !void {
    if (pending) |seq| try writeCode(out, seq.fallback);
}
