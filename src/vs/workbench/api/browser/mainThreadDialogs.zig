// Port of `src/vs/workbench/api/browser/mainThreadDialogs.ts`.
// Terminal adaptation: replaces native OS open/save file dialog windows with
// the workbench's QuickInput prompt prefilled with `defaultUri` or the active
// workspace folder, returning file URI components on accept and empty
// (`undefined`) on cancel.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const quick = @import("../../../platform/quickinput/common/quickInput.zig");

pub const MainThreadDialogs = struct {
    allocator: Allocator,
    quick_input: quick.IQuickInputService,
    default_dir: ?[]const u8 = null,
    pending: std.ArrayList(*DialogRequest) = .empty,

    const Mode = enum { open, save };

    const DialogRequest = struct {
        owner: *MainThreadDialogs,
        mode: Mode,
        storage: std.heap.ArenaAllocator,
        options: quick.SessionOptions,
        channel: ?*rpc.RpcProtocol = null,
        request_id: u32 = 0,
        visible: bool = false,
        accepted_path: ?[]u8 = null,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *DialogRequest = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.request_id = id;
            self.visible = true;
            self.owner.quick_input.showSession(self.options, .{
                .context = self,
                .on_accept = onAccept,
                .on_hide = onHide,
            }) catch {
                self.visible = false;
                self.finish();
            };
        }

        fn onAccept(context: *anyopaque, value: []const u8, _: []const []const u8) void {
            const self: *DialogRequest = @ptrCast(@alignCast(context));
            const trimmed = std.mem.trim(u8, value, " \t\r\n");
            if (trimmed.len > 0) {
                if (self.accepted_path) |old| self.owner.allocator.free(old);
                self.accepted_path = self.owner.allocator.dupe(u8, trimmed) catch null;
            }
            self.owner.quick_input.hideSession(self);
        }

        fn onHide(context: *anyopaque) void {
            const self: *DialogRequest = @ptrCast(@alignCast(context));
            self.visible = false;
            self.finish();
        }

        fn finish(self: *DialogRequest) void {
            const owner = self.owner;
            if (std.mem.indexOfScalar(*DialogRequest, owner.pending.items, self)) |idx| {
                _ = owner.pending.swapRemove(idx);
            }
            if (self.channel) |channel| {
                if (self.accepted_path) |path| {
                    var arena = std.heap.ArenaAllocator.init(owner.allocator);
                    defer arena.deinit();
                    const a = arena.allocator();
                    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
                    if (std_uri.jsonComponents(a, uri)) |components| {
                        switch (self.mode) {
                            .save => channel.sendReply(self.request_id, .{ .json = components }),
                            .open => {
                                var arr = std.json.Array.init(a);
                                arr.append(components) catch {};
                                channel.sendReply(self.request_id, .{ .json = .{ .array = arr } });
                            },
                        }
                    } else |_| {
                        channel.sendReply(self.request_id, .empty);
                    }
                } else {
                    channel.sendReply(self.request_id, .empty);
                }
            }
            if (self.accepted_path) |path| owner.allocator.free(path);
            self.storage.deinit();
            owner.allocator.destroy(self);
        }
    };

    pub fn init(allocator: Allocator, quick_input: quick.IQuickInputService) MainThreadDialogs {
        return .{ .allocator = allocator, .quick_input = quick_input };
    }

    pub fn deinit(self: *MainThreadDialogs) void {
        while (self.pending.items.len > 0) {
            const req = self.pending.items[self.pending.items.len - 1];
            req.channel = null;
            if (req.visible) self.quick_input.hideSession(req) else req.finish();
        }
        self.pending.deinit(self.allocator);
    }

    pub fn invoke(self: *MainThreadDialogs, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const mode: Mode = if (std.mem.eql(u8, method, "$showOpenDialog"))
            .open
        else if (std.mem.eql(u8, method, "$showSaveDialog"))
            .save
        else
            return ext_host_proxy.unsupportedActorReply(protocol.MainThreadDialogs.nid, method, arena);

        const req = try self.allocator.create(DialogRequest);
        errdefer self.allocator.destroy(req);
        req.* = .{
            .owner = self,
            .mode = mode,
            .storage = std.heap.ArenaAllocator.init(self.allocator),
            .options = .{ .free_input = true },
        };
        errdefer req.storage.deinit();
        const a = req.storage.allocator();

        var title: []const u8 = if (mode == .open) "Open Path" else "Save Path";
        var initial_value: []const u8 = self.default_dir orelse "";
        if (args.len > 0 and args[0] == .json and args[0].json == .object) {
            const opts = args[0].json.object;
            if (stringField(opts, "title")) |t| title = t else if (mode == .open) {
                if (stringField(opts, "openLabel")) |l| title = l;
            } else {
                if (stringField(opts, "saveLabel")) |l| title = l;
            }
            if (opts.get("defaultUri")) |uri_val| if (uri_val == .object) {
                if (std_uri.encodedResourceFromJson(a, uri_val)) |encoded| {
                    if (std.Uri.parse(encoded)) |parsed| {
                        if (std_uri.fsPath(parsed, a)) |fs_path| {
                            if (fs_path.len > 0) initial_value = fs_path;
                        } else |_| {}
                    } else |_| {}
                } else |_| {}
            };
        }
        req.options.title = try a.dupe(u8, title);
        req.options.prompt = try a.dupe(u8, if (mode == .open) "Enter file or folder path" else "Enter destination file path");
        req.options.value = try a.dupe(u8, initial_value);
        try self.pending.append(self.allocator, req);
        return .{ .deferred = .{ .context = req, .start = DialogRequest.start } };
    }
};

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string and val.string.len > 0) val.string else null;
}
