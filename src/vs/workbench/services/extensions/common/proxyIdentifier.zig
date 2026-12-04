// Port of `src/vs/workbench/services/extensions/common/proxyIdentifier.ts`.
//
// The concrete identifier table is generated from the pinned host's
// `extHost.protocol.ts`; `workbench/api/common/extHostProxy.zig` owns the
// lookups so this services contract stays independent of the API layer.
const std = @import("std");

pub const ProxyIdentifier = struct {
    nid: u8,
    sid: []const u8,
};

pub const SerializableObjectWithBuffers = struct {
    value: std.json.Value,
};
