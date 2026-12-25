// Port regression for `src/vs/workbench/api/browser/mainThreadLogService.ts`.
const std = @import("std");
const actor_mod = @import("../../browser/mainThreadLogService.zig");
const FileLoggerService = @import("../../../../platform/log/common/fileLog.zig").FileLoggerService;
const ProviderFileService = @import("../../../../platform/files/common/fileService.zig").ProviderFileService;
const DiskFileSystemProvider = @import("../../../../platform/files/node/diskFileSystemProvider.zig").DiskFileSystemProvider;
const std_uri = @import("../../../../base/common/stdUri.zig");
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");

test "MainThreadLogger: unformatted output preserves byte offsets and metadata" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "output.log" });
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
    const resource = rpc.Arg{ .json = try std_uri.jsonComponents(a, uri) };
    var disk = DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    var files = ProviderFileService.init(allocator);
    defer files.deinit();
    const registration = try files.registerProvider("file", disk.interface());
    defer registration.dispose();
    var loggers = FileLoggerService.init(allocator, std.testing.io, files.interface());
    defer loggers.deinit();
    var actor = actor_mod.MainThreadLoggerService{ .service = &loggers };
    const opts = rpc.Arg{ .json = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"zig-log\",\"name\":\"Zig\",\"donotUseFormatters\":true,\"donotRotate\":true,\"logLevel\":\"always\"}", .{}) };
    try std.testing.expect((try actor.invoke("$createLogger", &.{ resource, opts }, a)) == .empty);
    var writes: usize = 0;
    const listener = @import("../../../../platform/files/common/files.zig").IFileChangeListener{
        .context = &writes,
        .callback = struct {
            fn changed(context: *anyopaque, _: []const @import("../../../../platform/files/common/files.zig").IFileChange) void {
                const count: *usize = @ptrCast(@alignCast(context));
                count.* += 1;
            }
        }.changed,
    };
    disk.addChangeListener(listener);
    defer disk.removeChangeListener(listener);
    const messages = rpc.Arg{ .json = try std.json.parseFromSliceLeaky(std.json.Value, a, "[[3,\"hello\"],[3,\"é\\n\"]]", .{}) };
    try std.testing.expect((try actor.invoke("$log", &.{ resource, messages }, a)) == .empty);
    try std.testing.expect((try actor.invoke("$flush", &.{resource}, a)) == .empty);
    try std.testing.expectEqual(@as(usize, 1), writes);
    try std.testing.expectEqualStrings("helloé\n", try files.readFileUri(a, uri));
    // Disposing the registry entry does not delete the file.
    try std.testing.expectEqualStrings("zig-log", (try loggers.getLogger(uri)).?.options.id.?);
    try std.testing.expect((try actor.invoke("$setVisibility", &.{ resource, .{ .json = .{ .bool = false } } }, a)) == .empty);
    try std.testing.expect((try loggers.getLogger(uri)).?.options.hidden);
    try std.testing.expect((try actor.invoke("$deregisterLogger", &.{resource}, a)) == .empty);
    try std.testing.expect((try loggers.getLogger(uri)) == null);
    try std.testing.expectEqualStrings("helloé\n", try files.readFileUri(a, uri));
}

test "MainThreadLogger: setLogLevel pushes updates and respects default log level" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "level.log" });
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
    const resource = rpc.Arg{ .json = try std_uri.jsonComponents(a, uri) };
    var disk = DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    var files = ProviderFileService.init(allocator);
    defer files.deinit();
    const registration = try files.registerProvider("file", disk.interface());
    defer registration.dispose();
    var loggers = FileLoggerService.init(allocator, io, files.interface());
    defer loggers.deinit();

    const LogLevel = @import("../../../../platform/log/common/log.zig").LogLevel;
    const Spy = struct {
        calls: usize = 0,
        last_level: LogLevel = .off,
        had_resource: bool = false,

        fn setLevel(context: *anyopaque, level: LogLevel, res: ?std.Uri) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.last_level = level;
            self.had_resource = res != null;
        }
    };
    var spy = Spy{};
    var actor = actor_mod.MainThreadLoggerService.init(&loggers, .{ .context = &spy, .set_log_level = Spy.setLevel });
    defer actor.deinit();
    try actor.attach();

    // Omitted logLevel uses service.default_level (.info), not .trace.
    const opts = rpc.Arg{ .json = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"lvl\"}", .{}) };
    try std.testing.expect((try actor.invoke("$createLogger", &.{ resource, opts }, a)) == .empty);
    try std.testing.expectEqual(LogLevel.info, (try loggers.getLogLevel(uri)).?);

    // Changing resource log level notifies the extension host.
    try std.testing.expect(try loggers.setLogLevel(uri, .debug));
    try std.testing.expectEqual(@as(usize, 1), spy.calls);
    try std.testing.expectEqual(LogLevel.debug, spy.last_level);
    try std.testing.expect(spy.had_resource);

    // Changing default log level notifies with null resource.
    loggers.setDefaultLogLevel(.warning);
    try std.testing.expectEqual(@as(usize, 2), spy.calls);
    try std.testing.expectEqual(LogLevel.warning, spy.last_level);
    try std.testing.expect(!spy.had_resource);
}
