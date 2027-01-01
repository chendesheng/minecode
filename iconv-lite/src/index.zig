// Port of iconv-lite 0.7.0 lib/index.js for the codecs used by VS Code.
// Strings are UTF-8 slices. The caller owns all returned byte slices.
const std = @import("std");
const Allocator = std.mem.Allocator;
const aliases = @import("aliases.zig");
const streams = @import("streams.zig");
pub const Decoder = streams.Decoder;
pub const Encoder = streams.Encoder;
pub const Codec = aliases.Codec;

fn isYear(bytes: []const u8) bool {
    for (bytes) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

pub fn getCodec(name: []const u8) ?Codec {
    var key: [64]u8 = undefined;
    var len: usize = 0;
    const end = if (name.len >= 5 and name[name.len - 5] == ':' and
        isYear(name[name.len - 4 ..])) name.len - 5 else name.len;
    for (name[0..end]) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) continue;
        if (len == key.len) return null;
        key[len] = std.ascii.toLower(byte);
        len += 1;
    }
    return aliases.names.get(key[0..len]);
}

pub fn encodingExists(name: []const u8) bool {
    return getCodec(name) != null;
}

pub const DecodeOptions = struct { strip_bom: bool = true };
pub const EncodeOptions = struct { add_bom: bool = false };

pub fn getDecoder(name: []const u8, options: DecodeOptions) !Decoder {
    return .{ .codec = getCodec(name) orelse return error.UnknownEncoding, .strip_bom = options.strip_bom };
}

pub fn getEncoder(name: []const u8, options: EncodeOptions) !Encoder {
    return .{ .codec = getCodec(name) orelse return error.UnknownEncoding, .add_bom = options.add_bom };
}

pub fn decodeStream(reader: *std.Io.Reader, writer: *std.Io.Writer, name: []const u8, options: DecodeOptions) !void {
    var decoder = try getDecoder(name, options);
    try decoder.stream(reader, writer);
}

pub fn encodeStream(reader: *std.Io.Reader, writer: *std.Io.Writer, name: []const u8, options: EncodeOptions) !void {
    var encoder = try getEncoder(name, options);
    try encoder.stream(reader, writer);
}

fn collect(allocator: Allocator, converter: anytype, bytes: []const u8) ![]u8 {
    var result = try std.Io.Writer.Allocating.initCapacity(allocator, bytes.len);
    defer result.deinit();
    converter.write(bytes, &result.writer) catch |err| {
        if (err == error.WriteFailed) return error.OutOfMemory;
        return err;
    };
    converter.end(&result.writer) catch |err| {
        if (err == error.WriteFailed) return error.OutOfMemory;
        return err;
    };
    return result.toOwnedSlice();
}

pub fn decode(allocator: Allocator, bytes: []const u8, name: []const u8) ![]u8 {
    var decoder = try getDecoder(name, .{});
    return collect(allocator, &decoder, bytes);
}

pub fn encode(allocator: Allocator, text: []const u8, name: []const u8) ![]u8 {
    return encodeWithBOM(allocator, text, name, false);
}

pub fn encodeWithBOM(allocator: Allocator, text: []const u8, name: []const u8, with_bom: bool) ![]u8 {
    var encoder = try getEncoder(name, .{ .add_bom = with_bom });
    return collect(allocator, &encoder, text);
}
