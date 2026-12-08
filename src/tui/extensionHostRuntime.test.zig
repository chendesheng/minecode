// Native extension host lifecycle integration test.
const std = @import("std");
const TestWindow = @import("../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(@import("workbench.zig").TerminalWorkbench, @import("editorView.zig").View.createHandle);
const extensions_enablement = @import("../vs/workbench/services/extensionManagement/browser/extensionEnablementService.zig");
const extensions_service_mod = @import("../vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.zig");
const time_compat = @import("../vs/base/common/timeCompat.zig");

test "Extensions: host restart applies active removal without closing editors" {
    try verifyRestart(false);
}

test "Extensions: host restart can be requested by an extension" {
    try verifyRestart(true);
}

fn verifyRestart(from_extension: bool) !void {
    if (!@import("build_options").e2e) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "extensions/fixture-active");
    try tmp.dir.writeFile(io, .{ .sub_path = "extensions/fixture-active/package.json", .data = "{\"name\":\"active\",\"publisher\":\"fixture\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"},\"main\":\"./main.js\",\"activationEvents\":[\"*\"],\"contributes\":{\"configuration\":{\"properties\":{\"fixture.active.enabled\":{\"type\":\"boolean\",\"default\":true}}}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "extensions/fixture-active/main.js", .data = "exports.activate = context => context.subscriptions.push(require('vscode').commands.registerCommand('fixture.active.command', () => require('vscode').commands.executeCommand('workbench.action.restartExtensionHost')));" });
    try tmp.dir.writeFile(io, .{ .sub_path = "editor.txt", .data = "retain this editor" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const extension_dir = try std.fs.path.join(allocator, &.{ root, "extensions" });
    defer allocator.free(extension_dir);
    const editor_path = try std.fs.path.join(allocator, &.{ root, "editor.txt" });
    defer allocator.free(editor_path);
    const enablement = try extensions_enablement.ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    const service = try extensions_service_mod.ExtensionsWorkbenchService.init(allocator, io, .{ .user_location = extension_dir, .enablement = enablement });
    defer service.deinit();
    const window = try TestWindow.init(allocator, io, &.{editor_path}, 80, 24);
    defer window.deinit();
    const workbench = window.workbench;
    workbench.setExtensionsService(service);
    const abstract = @import("../vs/workbench/services/extensions/common/abstractExtensionService.zig");
    const paths = try abstract.resolveEnabledPaths(allocator, io, service.enabledDescriptions(), "host/dist");
    defer abstract.freePaths(allocator, paths);
    const Extensions = @import("../vs/workbench/api/browser/extensionHostAdapter.zig").Extensions;
    var host: ?*Extensions = try Extensions.init(allocator, io, workbench.extensionHostServices(), paths, root, "host/dist");
    defer if (host) |ext| ext.deinit();
    var runtime: @import("extensionHostRuntime.zig").ExtensionHostRuntime = .{ .workbench = workbench, .service = service, .host = &host, .user_data_dir = root, .runtime_dir = "host/dist" };
    try runtime.attach();
    defer runtime.detach();
    const deadline = time_compat.milliTimestamp(io) + 10_000;
    while ((workbench.commands.get("fixture.active.command") == null or service.getRuntimeStatus("fixture.active").?.activation_times == null) and time_compat.milliTimestamp(io) < deadline) {
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 10);
    }
    try std.testing.expect(workbench.commands.get("fixture.active.command") != null);
    try std.testing.expect(workbench.configuration.?.registry.getConfigurationProperties().contains("fixture.active.enabled"));
    const activation = service.getRuntimeStatus("FIXTURE.ACTIVE").?.activation_times orelse return error.ExpectedActivationStatus;
    try std.testing.expect(activation.startup);
    try std.testing.expectEqualStrings("*", activation.activation_event);
    try std.testing.expect(activation.activate_call_time >= 0);
    const tab = workbench.activeTab().?;
    if (from_extension) {
        const old_pid = host.?.host.child.native.id;
        var vetoed = false;
        const listener = try runtime.on_will_stop.?.listenDisposable(&vetoed, struct {
            fn veto(event: @import("../vs/workbench/services/extensions/common/extensions.zig").WillStopEvent, called: *bool) !void {
                called.* = true;
                event.veto(true);
            }
        }.veto);
        try workbench.commands.execute("workbench.action.restartExtensionHost");
        try std.testing.expect(vetoed);
        try std.testing.expectEqual(old_pid, host.?.host.child.native.id);
        listener.dispose();
        try tab.editor.insertText("dirty ");
        try workbench.commands.execute("fixture.active.command");
        const restart_deadline = time_compat.milliTimestamp(io) + 10_000;
        while (time_compat.milliTimestamp(io) < restart_deadline) {
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
            if (host != null and host.?.host.child.native.id != old_pid and !runtime.restarting and workbench.commands.get("fixture.active.command") != null) break;
            time_compat.sleepMillis(io, 1);
        }
        try std.testing.expect(host != null and host.?.host.child.native.id != old_pid);
        try std.testing.expect(!runtime.restarting);
        try std.testing.expect(workbench.commands.get("fixture.active.command") != null);
        try std.testing.expect(workbench.activeTab().? == tab);
        try std.testing.expect(tab.editor.document.isDirty());
    } else {
        try std.testing.expect(try service.setEnablement("fixture.active", .DisabledGlobally));
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        try std.testing.expectEqual(abstract.RuntimeInventory.Action.RestartExtensions, service.runtimeState("fixture.active").?);
        try service.restartExtensions();
        try std.testing.expect(host == null);
        try std.testing.expect(service.getRuntimeStatus("fixture.active") == null);
        try std.testing.expect(workbench.commands.get("fixture.active.command") == null);
        try std.testing.expect(!workbench.configuration.?.registry.getConfigurationProperties().contains("fixture.active.enabled"));
        try std.testing.expect(workbench.activeTab().? == tab);
        try std.testing.expect(service.runtimeState("fixture.active") == null);
    }
}
