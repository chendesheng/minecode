// Port of vscode/extensions/git/src/ipc/ipcClient.ts, askpass-main.ts and
// git-editor-main.ts. The native executable speaks framed local IPC directly.
const std = @import("std");
const Connection = @import("../../../../vs/base/parts/ipc/node/ipc.net.zig").Connection;

pub const Kind = enum(u8) { askpass, editor };
pub const max_size = 16384;

pub fn read(connection: Connection, io: std.Io, data: []u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const n = try connection.read(io, data[offset..]);
        if (n == 0) return error.EndOfStream;
        offset += n;
    }
}

pub fn receive(connection: Connection, io: std.Io, buffer: []u8) ![]u8 {
    var header: [2]u8 = undefined;
    try read(connection, io, &header);
    const size = std.mem.readInt(u16, &header, .little);
    if (size > buffer.len) return error.MessageTooLong;
    try read(connection, io, buffer[0..size]);
    return buffer[0..size];
}

pub fn send(connection: Connection, io: std.Io, bytes: []const u8) !void {
    if (bytes.len > max_size) return error.MessageTooLong;
    var header: [2]u8 = undefined;
    std.mem.writeInt(u16, &header, @intCast(bytes.len), .little);
    try connection.writeAll(io, &header);
    try connection.writeAll(io, bytes);
}

pub fn run(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, kind: Kind, arg: []const u8) !u8 {
    const endpoint = env.get("MINECODE_GIT_IPC") orelse return 1;
    const token = env.get("MINECODE_GIT_TOKEN") orelse return 1;
    if (token.len != 64) return 1;
    const path = if (kind == .editor) try std.Io.Dir.cwd().realPathFileAlloc(io, arg, a) else null;
    defer if (path) |p| a.free(p);
    const connection = try Connection.connect(a, io, endpoint);
    defer connection.close(io);
    try connection.writeAll(io, token);
    try connection.writeAll(io, &.{@backingInt(kind)});
    try send(connection, io, path orelse arg);
    var buffer: [max_size]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const answer = try receive(connection, io, &buffer);
    if (answer.len == 0) return 1;
    if (kind == .askpass) {
        try std.Io.File.stdout().writeStreamingAll(io, answer);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    }
    return 0;
}
