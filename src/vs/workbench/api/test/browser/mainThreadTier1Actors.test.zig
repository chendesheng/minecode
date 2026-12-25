// Port tests for `MainThreadDecorations`, `MainThreadLocalization`,
// `MainThreadUrls`, and `MainThreadDialogs`.
const std = @import("std");
const MainThreadDecorations = @import("../../browser/mainThreadDecorations.zig").MainThreadDecorations;
const MainThreadLocalization = @import("../../browser/mainThreadLocalization.zig").MainThreadLocalization;
const MainThreadUrls = @import("../../browser/mainThreadUrls.zig").MainThreadUrls;
const DecorationsService = @import("../../../services/decorations/browser/decorationsService.zig").DecorationsService;
const ProviderFileService = @import("../../../../platform/files/common/fileService.zig").ProviderFileService;
const DiskFileSystemProvider = @import("../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const std_uri = @import("../../../../base/common/stdUri.zig");
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");

test "MainThreadDecorations: caches async decorations and invalidates on $onDidChange" {
    const allocator = std.testing.allocator;
    var service = DecorationsService.init(allocator);
    defer service.deinit();

    const Proxy = struct {
        requests: usize = 0,
        last_cb: ?rpc.ReplyCallback = null,

        fn request(ctx: *anyopaque, _: []const u8, _: []const rpc.Arg, cb: rpc.ReplyCallback) anyerror!IDisposable {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requests += 1;
            self.last_cb = cb;
            return .none;
        }
    };
    var proxy = Proxy{};
    var actor = MainThreadDecorations.init(allocator, &service, .{ .context = &proxy, .request = Proxy.request });
    defer actor.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    _ = try actor.invoke("$registerDecorationProvider", &.{ .{ .json = .{ .integer = 1 } }, .{ .json = .{ .string = "git" } } }, a);

    const uri = try std.Uri.parse("file:///tmp/demo.zig");
    try std.testing.expect(service.interface().getDecoration(uri) == null);
    try std.testing.expectEqual(@as(usize, 1), proxy.requests);

    const reply_json = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"1\":[false,\"Modified\",\"M\",{\"id\":\"gitDecoration.modifiedResourceForeground\"}]}", .{});
    proxy.last_cb.?.call(.{ .json = reply_json });

    const data = service.interface().getDecoration(uri).?;
    try std.testing.expectEqualStrings("gitDecoration.modifiedResourceForeground", data.color.?);
    try std.testing.expectEqualStrings("Modified", data.tooltip.?);

    var changed = std.json.Array.init(a);
    try changed.append(try std_uri.jsonComponents(a, uri));
    _ = try actor.invoke("$onDidChange", &.{ .{ .json = .{ .integer = 1 } }, .{ .json = .{ .array = changed } } }, a);
    try std.testing.expect(service.interface().getDecoration(uri) == null);
    try std.testing.expectEqual(@as(usize, 2), proxy.requests);
}

test "MainThreadLocalization: returns empty built-in URI and reads bundle contents" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bundle.l10n.json", .data = "{\"hello\":\"world\"}" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "bundle.l10n.json" });
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };

    var disk = DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    var files = ProviderFileService.init(allocator);
    defer files.deinit();
    const reg = try files.registerProvider("file", disk.interface());
    defer reg.dispose();

    const actor = MainThreadLocalization.init(files.interface());
    try std.testing.expect((try actor.invoke("$fetchBuiltInBundleUri", &.{ .{ .json = .{ .string = "ext" } }, .{ .json = .{ .string = "en" } } }, a)) == .empty);

    const reply = try actor.invoke("$fetchBundleContents", &.{.{ .json = try std_uri.jsonComponents(a, uri) }}, a);
    try std.testing.expect(reply == .json and reply.json == .string);
    try std.testing.expectEqualStrings("{\"hello\":\"world\"}", reply.json.string);
}

test "MainThreadUrls: registers URI handler, builds app URI, and dispatches external callbacks" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Spy = struct {
        dispatched_handle: u32 = 0,
        fn onUri(ctx: *anyopaque, handle: u32, _: std.json.Value) anyerror!void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).dispatched_handle = handle;
        }
    };
    var spy = Spy{};
    var actor = MainThreadUrls.init(allocator, .{ .context = &spy, .handle_external_uri = Spy.onUri });
    defer actor.deinit();

    const ext_id = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"value\":\"pub.auth\"}", .{});
    _ = try actor.invoke("$registerUriHandler", &.{ .{ .json = .{ .integer = 7 } }, .{ .json = ext_id }, .{ .json = .{ .string = "Auth" } } }, a);

    const input_uri = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"scheme\":\"vscode\",\"authority\":\"pub.auth\",\"path\":\"/cb\"}", .{});
    const app_uri = try actor.invoke("$createAppUri", &.{.{ .json = input_uri }}, a);
    try std.testing.expect(app_uri == .json and app_uri.json == .object);
    try std.testing.expectEqualStrings("minecode", app_uri.json.object.get("scheme").?.string);

    const callback = try std.Uri.parse("minecode://pub.auth/cb?code=123");
    try std.testing.expect(try actor.dispatchExternalUri(callback));
    try std.testing.expectEqual(@as(u32, 7), spy.dispatched_handle);

    _ = try actor.invoke("$unregisterUriHandler", &.{.{ .json = .{ .integer = 7 } }}, a);
    try std.testing.expect(!try actor.dispatchExternalUri(callback));
}
