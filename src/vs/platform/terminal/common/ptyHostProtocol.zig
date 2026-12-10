// Wire framing for the native pty host. VS Code sends its pty RPC over the
// shared IPC protocol; the terminal port keeps the same host boundary but uses
// a length-prefixed JSON stream because the native host has no channel proxy.
const std = @import("std");
const ipc = @import("../../../base/parts/ipc/node/ipc.net.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_frame: usize = 16 * 1024 * 1024;

pub fn writeValue(allocator: Allocator, io: Io, connection: ipc.Connection, value: std.json.Value) !void {
    const body = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(body);
    if (body.len > max_frame) return error.FrameTooLarge;
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(body.len), .little);
    try connection.writeAll(io, &header);
    try connection.writeAll(io, body);
}

/// Reads one frame. A clean EOF before a header returns null; a truncated
/// frame is an error so the owner can tear down a broken host connection.
pub fn readValue(allocator: Allocator, io: Io, connection: ipc.Connection) !?std.json.Value {
    var header: [4]u8 = undefined;
    const first = try readExact(io, connection, &header);
    if (first == 0) return null;
    if (first != header.len) return error.TruncatedFrame;
    const length = std.mem.readInt(u32, &header, .little);
    if (length > max_frame) return error.FrameTooLarge;
    const body = try allocator.alloc(u8, length);
    defer allocator.free(body);
    if (try readExact(io, connection, body) != body.len) return error.TruncatedFrame;
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch return error.InvalidFrame;
}

fn readExact(io: Io, connection: ipc.Connection, buffer: []u8) !usize {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const n = try connection.read(io, buffer[filled..]);
        if (n == 0) return filled;
        filled += n;
    }
    return filled;
}

pub fn encodeBytes(allocator: Allocator, bytes: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const output = try allocator.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(output, bytes);
}

pub fn decodeBytes(allocator: Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(text);
    const output = try allocator.alloc(u8, size);
    errdefer allocator.free(output);
    try decoder.decode(output, text);
    return output;
}
