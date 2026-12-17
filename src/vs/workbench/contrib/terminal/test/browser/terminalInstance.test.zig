// Port of src/vs/workbench/contrib/terminal/test/browser/terminalInstance.test.ts.
// The PTY lifecycle tests use the native backend and task reuse path.
const std = @import("std");
const TerminalInstance = @import("../../browser/terminalInstance.zig").TerminalInstance;

test "TerminalInstance: custom key handler respects commands, Meta and chord mode" {
    const Config = @import("../../browser/terminalConfigurationService.zig").TerminalConfigurationService;
    const Resolution = @import("../../../../../platform/keybinding/common/keybindingResolver.zig").ResolutionResult;
    const send = TerminalInstance.shouldSendToShell;
    var config: Config = .{};
    const zoom: Resolution = .{ .kind = .KbFound, .commandId = "workbench.action.zoomIn" };
    const other: Resolution = .{ .kind = .KbFound, .commandId = "test.metaKeyInterceptCommand" };
    const prefix: Resolution = .{ .kind = .MoreChordsNeeded };
    try std.testing.expect(!send(.{}, zoom, false, &config, config.shouldCommandSkipShell(zoom.commandId.?)));
    try std.testing.expect(send(.{}, other, false, &config, false));
    try std.testing.expect(!send(.{ .meta_key = true }, other, false, &config, false));
    try std.testing.expect(send(.{ .meta_key = true }, .{ .kind = .NoMatchingKb }, false, &config, false));
    try std.testing.expect(!send(.{}, prefix, false, &config, false));
    try std.testing.expect(send(.{ .key = "Escape" }, prefix, false, &config, false));
    config.send_keybindings_to_shell = true;
    try std.testing.expect(send(.{ .meta_key = true }, zoom, false, &config, true));
    try std.testing.expect(!send(.{}, prefix, false, &config, false));
    config.allow_chords = false;
    try std.testing.expect(send(.{}, prefix, false, &config, false));
    try std.testing.expect(!send(.{ .key = "Escape" }, prefix, true, &config, false));
}

test "TerminalInstance: exited native process is relaunched on reuse" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const instance = TerminalInstance.create(allocator, io, 41, .{
        .shell = "/bin/sh",
        .args = &.{ "-c", "exit 0" },
        .profile_name = "sh",
    }) catch |err| switch (err) {
        error.PtyOpenFailed => return error.SkipZigTest,
        else => return err,
    };
    defer instance.deinit();
    try std.testing.expect(instance.waitForExit(2000));
    instance.onProcessExit();
    try std.testing.expect(instance.exit != null);
    try std.testing.expect(instance.canReuseProcess());
    try instance.reuseProcess(.{
        .shell = "/bin/sh",
        .args = &.{ "-c", "exit 0" },
        .name = "reused task",
    });
    try std.testing.expect(instance.exit == null);
    try std.testing.expectEqualStrings("/bin/sh", instance.shell_path);
    try std.testing.expectEqualStrings("reused task", instance.static_title.?);
    try std.testing.expect(instance.waitForExit(2000));
    instance.onProcessExit();
}

test "TerminalInstance: host-backed process streams output and exits" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const pty_host = @import("../../../../../platform/terminal/node/ptyHost.zig");
    const service = @import("../../../../../platform/terminal/node/ptyHostService.zig");
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const endpoint = try std.fmt.allocPrint(allocator, "/tmp/minecode-pty-instance-{s}.sock", .{&std.fmt.bytesToHex(random, .lower)});
    defer allocator.free(endpoint);
    const Thread = struct {
        fn run(path: []const u8) void {
            _ = pty_host.run(std.heap.page_allocator, std.testing.io, path) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Thread.run, .{endpoint});
    defer thread.join();
    var client: *service.PtyHostService = undefined;
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        client = service.PtyHostService.connect(allocator, io, endpoint) catch {
            io.sleep(.fromMilliseconds(5), .awake) catch {};
            continue;
        };
        break;
    } else return error.HostNotReady;
    defer client.deinit();
    var window: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = io };
    const instance = TerminalInstance.create(allocator, io, 42, .{
        .window = &window,
        .shell = "/bin/sh",
        .args = &.{ "-c", "printf host-output; exit 0" },
        .profile_name = "sh",
        .pty_host = client,
    }) catch |err| switch (err) {
        error.PtyOpenFailed, error.PtyHostSpawnFailed => return error.SkipZigTest,
        else => return err,
    };
    defer instance.deinit();
    try std.testing.expect(instance.isHostProcess());
    try std.testing.expect(instance.processId() != null);
    var saw_output = false;
    var polls: usize = 0;
    while (instance.exit == null and polls < 500) : (polls += 1) {
        if (client.fd()) |fd| {
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if ((std.posix.poll(&fds, 100) catch 0) == 0) continue;
        }
        if (client.poll() catch false) saw_output = (try instance.feedOutput()) or saw_output;
        if (instance.hostExitReady()) instance.onProcessExit();
    }
    try std.testing.expect(saw_output);
    try std.testing.expect(instance.exit != null);
    try std.testing.expectEqual(@as(?i32, 0), instance.exit.?.code);

    // Replacing the host process must retire outstanding notifications.
    try instance.reuseProcess(.{
        .shell = "/bin/sh",
        .args = &.{ "-c", "printf replacement; exit 3" },
        .profile_name = "sh",
    });
    try std.testing.expect(!window.dispatch(std.math.maxInt(i64)));
    polls = 0;
    var received = false;
    while (instance.exit == null and polls < 50) : (polls += 1) {
        var fds = [_]std.posix.pollfd{.{ .fd = client.fd().?, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 100) == 0) continue;
        if (!try client.poll()) break;
        received = window.dispatch(std.math.maxInt(i64)) or received;
    }
    try std.testing.expect(received);
    try std.testing.expectEqual(@as(?i32, 3), (instance.exit orelse return error.MissingExit).code);
}
