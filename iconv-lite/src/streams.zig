// Port of iconv-lite lib/streams.js, lib/bom-handling.js and the UTF codecs.
// A std.Io.Writer receives the output of each write and end. UTF-8 text
// chunks may split a scalar, so encoders also retain incomplete bytes.
// UTF-16 decoders keep a high surrogate until it can be emitted as UTF-8.
const std = @import("std");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Codec = @import("aliases.zig").Codec;
const legacy = @import("iconv.zig");

/// Four bytes suffice for a scalar, a UTF-16 surrogate pair, or the
/// longest path in any of the supported multibyte decode tries.
const Carry = struct {
    bytes: [4]u8 = undefined,
    len: usize = 0,
    finished: bool = false,

    fn write(self: *Carry, converter: anytype, chunk: []const u8, out: *Writer) !void {
        if (self.finished) return error.StreamEnded;
        errdefer self.finished = true;
        var rest = chunk;
        while (self.len > 0 and rest.len > 0) {
            self.bytes[self.len] = rest[0];
            self.len += 1;
            rest = rest[1..];
            const used = try converter.convert(self.bytes[0..self.len], false, out);
            self.len -= used;
            @memmove(self.bytes[0..self.len], self.bytes[used..][0..self.len]);
        }
        if (rest.len == 0) return;
        const used = try converter.convert(rest, false, out);
        const tail = rest[used..];
        std.debug.assert(tail.len < self.bytes.len);
        @memcpy(self.bytes[0..tail.len], tail);
        self.len = tail.len;
    }

    fn end(self: *Carry, converter: anytype, out: *Writer) !void {
        self.finished = true;
        if (self.len > 0) _ = try converter.convert(self.bytes[0..self.len], true, out);
        self.len = 0;
    }
};

/// A missing result needs more input. On malformed input consume the
/// maximal valid prefix, leaving the offending byte for the next scalar.
const Utf8Unit = struct { len: usize, valid: bool };

fn utf8Unit(bytes: []const u8) ?Utf8Unit {
    const lead = bytes[0];
    const len: usize = switch (lead) {
        0...0x7f => 1,
        0xc2...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf4 => 4,
        else => return .{ .len = 1, .valid = false },
    };
    var low: u8 = if (lead == 0xe0) 0xa0 else if (lead == 0xf0) 0x90 else 0x80;
    var high: u8 = if (lead == 0xed) 0x9f else if (lead == 0xf4) 0x8f else 0xbf;
    for (1..len) |i| {
        if (i == bytes.len) return null;
        if (bytes[i] < low or bytes[i] > high) return .{ .len = i, .valid = false };
        low = 0x80;
        high = 0xbf;
    }
    return .{ .len = len, .valid = true };
}

pub const Decoder = struct {
    codec: Codec,
    strip_bom: bool,
    carry: Carry = .{},

    pub fn write(self: *Decoder, bytes: []const u8, out: *Writer) !void {
        try self.carry.write(self, bytes, out);
    }

    pub fn stream(self: *Decoder, reader: *Reader, out: *Writer) !void {
        try pump(self, reader, out);
    }

    pub fn end(self: *Decoder, out: *Writer) !void {
        if (self.carry.finished) return;
        try self.carry.end(self, out);
    }

    fn convert(self: *Decoder, bytes: []const u8, final: bool, out: *Writer) !usize {
        return switch (self.codec) {
            .legacy => |codec| legacy.decode(bytes, codec, final, out),
            .utf8 => self.decodeUTF8(bytes, final, out),
            .utf16le => self.decodeUTF16(bytes, final, .little, out),
            .utf16be => self.decodeUTF16(bytes, final, .big, out),
        };
    }

    fn decodeUTF8(self: *Decoder, bytes: []const u8, final: bool, out: *Writer) !usize {
        var start: usize = 0;
        if (self.strip_bom) {
            const bom = "\xef\xbb\xbf";
            if (!final and bytes.len < bom.len and std.mem.startsWith(u8, bom, bytes)) return 0;
            if (std.mem.startsWith(u8, bytes, bom)) start = bom.len;
            self.strip_bom = false;
        }
        if (std.unicode.utf8ValidateSlice(bytes[start..])) {
            try out.writeAll(bytes[start..]);
            return bytes.len;
        }
        var i = start;
        while (i < bytes.len) {
            const unit = utf8Unit(bytes[i..]) orelse {
                try out.writeAll(bytes[start..i]);
                if (!final) return i;
                try out.writeAll("�");
                return bytes.len;
            };
            if (!unit.valid) {
                try out.writeAll(bytes[start..i]);
                try out.writeAll("�");
                start = i + unit.len;
            }
            i += unit.len;
        }
        try out.writeAll(bytes[start..]);
        return i;
    }

    fn decodeUTF16(self: *Decoder, bytes: []const u8, final: bool, endian: std.builtin.Endian, out: *Writer) !usize {
        var i: usize = 0;
        while (i + 1 < bytes.len) {
            const unit = std.mem.readInt(u16, bytes[i..][0..2], endian);
            if (self.strip_bom) {
                self.strip_bom = false;
                if (unit == 0xfeff) {
                    i += 2;
                    continue;
                }
            }
            var scalar: usize = unit;
            if (unit >= 0xd800 and unit <= 0xdbff) {
                if (i + 4 > bytes.len and !final) break;
                if (i + 4 <= bytes.len) {
                    const next = std.mem.readInt(u16, bytes[i + 2 ..][0..2], endian);
                    if (next >= 0xdc00 and next <= 0xdfff) {
                        scalar = 0x10000 + ((scalar - 0xd800) << 10) + (next - 0xdc00);
                        i += 2;
                    }
                }
            }
            try legacy.appendScalar(out, scalar);
            i += 2;
        }
        // iconv-lite discards an unmatched final byte.
        return if (final) bytes.len else i;
    }
};

pub const Encoder = struct {
    codec: Codec,
    add_bom: bool,
    carry: Carry = .{},
    sequence: ?legacy.Sequence = null,

    pub fn write(self: *Encoder, text: []const u8, out: *Writer) !void {
        if (self.carry.finished) return error.StreamEnded;
        errdefer self.carry.finished = true;
        if (self.add_bom) {
            self.add_bom = false;
            try out.writeAll(switch (self.codec) {
                .utf8 => "\xef\xbb\xbf",
                .utf16le => "\xff\xfe",
                .utf16be => "\xfe\xff",
                .legacy => "",
            });
        }
        try self.carry.write(self, text, out);
    }

    pub fn stream(self: *Encoder, reader: *Reader, out: *Writer) !void {
        try pump(self, reader, out);
    }

    pub fn end(self: *Encoder, out: *Writer) !void {
        if (self.carry.finished) return;
        try self.carry.end(self, out);
        try legacy.end(self.sequence, out);
    }

    fn convert(self: *Encoder, bytes: []const u8, final: bool, out: *Writer) !usize {
        if (self.codec == .utf8 and std.unicode.utf8ValidateSlice(bytes)) {
            try out.writeAll(bytes);
            return bytes.len;
        }
        var i: usize = 0;
        while (i < bytes.len) {
            const unit = utf8Unit(bytes[i..]) orelse {
                if (final) return error.InvalidUtf8;
                break;
            };
            if (!unit.valid) return error.InvalidUtf8;
            const scalar = try std.unicode.utf8Decode(bytes[i..][0..unit.len]);
            switch (self.codec) {
                .legacy => |codec| try legacy.encode(scalar, codec, &self.sequence, out),
                .utf16le => try writeUTF16(out, scalar, .little),
                .utf16be => try writeUTF16(out, scalar, .big),
                .utf8 => {},
            }
            i += unit.len;
        }
        if (self.codec == .utf8) try out.writeAll(bytes[0..i]);
        return i;
    }

    fn writeUTF16(out: *Writer, scalar: u21, endian: std.builtin.Endian) !void {
        var bytes: [4]u8 = undefined;
        if (scalar < 0x10000) {
            std.mem.writeInt(u16, bytes[0..2], @intCast(scalar), endian);
            return out.writeAll(bytes[0..2]);
        }
        const value = scalar - 0x10000;
        std.mem.writeInt(u16, bytes[0..2], @intCast(0xd800 + (value >> 10)), endian);
        std.mem.writeInt(u16, bytes[2..4], @intCast(0xdc00 + (value & 0x3ff)), endian);
        try out.writeAll(&bytes);
    }
};

/// Pump one reader into a caller-owned writer. The caller controls flushing
/// the underlying writer, including any data written before this stream.
fn pump(converter: anytype, reader: *Reader, out: *Writer) !void {
    var buffer: [8192]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&buffer};
        const n = reader.readVec(&slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n != 0) try converter.write(buffer[0..n], out);
    }
    try converter.end(out);
}
