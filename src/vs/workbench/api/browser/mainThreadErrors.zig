// Port of src/vs/workbench/api/browser/mainThreadErrors.ts.
// The terminal error sink is the workbench log rather than a browser console.
const std = @import("std");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const logger = std.log.scoped(.extension_host);

pub fn invoke(method: []const u8, args: []const rpc.Arg, arena: std.mem.Allocator) !rpc.HandlerReply {
    if (!std.mem.eql(u8, method, "$onUnexpectedError")) return .{ .err = .{ .name = "Unsupported", .message = method } };
    if (args.len == 0 or args[0] != .json) return error.InvalidArguments;
    const value = args[0].json;
    if (value == .object) {
        const name = string(value, "name") orelse "Error";
        const message = string(value, "message") orelse "";
        // Upstream onUnexpectedError intentionally ignores cancellation.
        if (std.mem.eql(u8, name, "Canceled") and std.mem.eql(u8, message, "Canceled")) return .empty;
        const stack = string(value, "stack") orelse "";
        if (message.len == 0 and stack.len == 0) {
            const serialized = try std.json.Stringify.valueAlloc(arena, value, .{});
            logger.warn("Unexpected extension host error: {s}", .{serialized});
        } else if (stack.len == 0) {
            logger.warn("{s}: {s}", .{ name, message });
        } else {
            logger.warn("{s}: {s}\n{s}", .{ name, message, stack });
        }
    } else {
        const serialized = try std.json.Stringify.valueAlloc(arena, value, .{});
        logger.warn("Unexpected extension host error: {s}", .{serialized});
    }
    return .empty;
}

fn string(value: std.json.Value, key: []const u8) ?[]const u8 {
    const entry = value.object.get(key) orelse return null;
    return if (entry == .string) entry.string else null;
}
