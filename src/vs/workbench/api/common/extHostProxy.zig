//! Concrete proxy identifiers and RPC fallbacks derived from the generated
//! extension-host protocol table.
//!
//! Upstream keeps `extHost.protocol.ts` in the API layer, and the extension
//! services pass proxy identifiers through their RPC contracts. The Zig port
//! centralizes every table lookup here so `workbench/services` stays free of
//! `workbench/api` imports.
const std = @import("std");
const protocol = @import("./extHost.protocol.zig");
const proxy = @import("../../services/extensions/common/proxyIdentifier.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");

pub const ProxyIdentifier = proxy.ProxyIdentifier;

/// `nid` is one-based and 0 is never a valid identifier.
pub fn createProxyIdentifier(nid: u8) ?ProxyIdentifier {
    const entry = protocol.identifier(nid) orelse return null;
    return .{ .nid = entry.nid, .sid = entry.sid };
}

pub fn identifierFromEnum(nid: anytype) ProxyIdentifier {
    const value: u8 = @backingInt(nid);
    return .{ .nid = value, .sid = protocol.identifier(value).?.sid };
}

pub fn getStringIdentifierForProxy(nid: u8) []const u8 {
    return if (protocol.identifier(nid)) |entry| entry.sid else "unknown";
}

/// The generated protocol distinguishes requests that have a return value
/// from void notifications. Log both by actor and method, but reject only
/// requests: the upstream host does not consume notification results.
pub fn unsupportedActorReply(nid: u8, method: []const u8, arena: std.mem.Allocator) rpc.HandlerReply {
    const actor = getStringIdentifierForProxy(nid);
    std.log.warn("Unimplemented extension host RPC: {s}.{s} (actor {d})", .{ actor, method, nid });
    if (protocol.methodFor(nid, method)) |definition| {
        if (definition.kind == .notification) return .empty;
    }
    return .{ .err = .{
        .name = "Unsupported",
        .message = std.fmt.allocPrint(arena, "{s}.{s} is not implemented", .{ actor, method }) catch "Extension host RPC is not implemented",
    } };
}

test "generated identifier table is complete and unique" {
    try std.testing.expectEqual(@as(u8, 171), protocol.max_nid);
    try std.testing.expectEqual(@as(usize, 89), protocol.main_context_count);
    try std.testing.expectEqual(@as(usize, 82), protocol.ext_host_context_count);
    try std.testing.expect(protocol.identifier(0) == null);
    try std.testing.expect(protocol.identifier(1) != null);
    try std.testing.expect(protocol.identifier(171) != null);
    try std.testing.expect(protocol.identifier(172) == null);

    var seen = std.StringHashMap(void).init(std.testing.allocator);
    defer seen.deinit();
    var nid: u16 = 1;
    while (nid <= protocol.max_nid) : (nid += 1) {
        const entry = protocol.identifier(@intCast(nid)).?;
        try std.testing.expect(entry.sid.len > 0);
        try std.testing.expect(!seen.contains(entry.sid));
        try seen.put(entry.sid, {});
    }

    try std.testing.expectEqualStrings("MainThreadChatSkills", protocol.identifier(7).?.sid);
    try std.testing.expectEqualStrings("MainThreadDiaglogs", protocol.identifier(17).?.sid);
    try std.testing.expectEqualStrings("MainThreadSpeechProvider", protocol.identifier(39).?.sid);
    try std.testing.expectEqualStrings("MainThreadNotebookDocumentsShape", protocol.identifier(64).?.sid);
    try std.testing.expectEqualStrings("ExtHostChatAgents", protocol.identifier(145).?.sid);
}
