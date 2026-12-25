// Port of `src/vs/workbench/api/browser/mainThreadClipboard.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const IClipboardService = @import("../../../platform/clipboard/common/clipboardService.zig").IClipboardService;

pub const MainThreadClipboard = struct {
    clipboard: IClipboardService,

    pub fn init(clipboard: IClipboardService) MainThreadClipboard {
        return .{ .clipboard = clipboard };
    }

    pub fn invoke(self: *MainThreadClipboard, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$readText")) {
            const text = try self.clipboard.readText(arena);
            return .{ .json = .{ .string = text } };
        }
        if (std.mem.eql(u8, method, "$writeText")) {
            if (args.len != 1 or args[0] != .json or args[0].json != .string) return error.InvalidClipboardText;
            try self.clipboard.writeText(args[0].json.string);
            return .empty;
        }
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadClipboard.nid, method, arena);
    }
};
