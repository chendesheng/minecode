// Port of `src/vs/workbench/api/browser/mainThreadLocalization.ts`.
// Terminal adaptation: Minecode has no installed language packs so
// `$fetchBuiltInBundleUri` returns empty (`undefined`), while
// `$fetchBundleContents` reads the requested localization bundle via
// `IFileService`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const IFileService = @import("../../../platform/files/common/files.zig").IFileService;

pub const MainThreadLocalization = struct {
    files: IFileService,

    pub fn init(files: IFileService) MainThreadLocalization {
        return .{ .files = files };
    }

    pub fn invoke(self: *const MainThreadLocalization, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$fetchBuiltInBundleUri")) {
            return .empty;
        }
        if (std.mem.eql(u8, method, "$fetchBundleContents")) {
            if (args.len == 0 or args[0] != .json) return error.InvalidArguments;
            const resource = try std.Uri.parse(try std_uri.encodedResourceFromJson(arena, args[0].json));
            const contents = try self.files.readFile(arena, resource);
            return .{ .json = .{ .string = contents } };
        }
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadLocalization.nid, method, arena);
    }
};
