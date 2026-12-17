// Native extension host lifecycle integration tests. Instantiated from
// `src/extension_host_tests.zig` and `src/tui_tests.zig` with `TerminalWorkbench`.
const std = @import("std");
const extensions_enablement = @import("../../services/extensionManagement/browser/extensionEnablementService.zig");
const extensions_service_mod = @import("../../contrib/extensions/browser/extensionsWorkbenchService.zig");
const time_compat = @import("../../../base/common/timeCompat.zig");

pub fn Tests(comptime Workbench: type) type {
    const TestWindow = @import("../browser/workbenchTestServices.zig").TestWindow(
        Workbench,
        @import("../../../editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle,
    );
    return struct {
        const WindowExtensionHost = @import("../../electron-browser/extensionHostRuntime.zig").WindowExtensionHost;

        test "WindowExtensionHost: empty inventory attaches without a process and releases listeners" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const enablement = try extensions_enablement.ExtensionEnablementService.init(allocator, null);
            defer enablement.deinit();
            const service = try extensions_service_mod.ExtensionsWorkbenchService.init(allocator, io, .{ .enablement = enablement });
            defer service.deinit();
            const window = try TestWindow.init(allocator, io, &.{}, 80, 24);
            defer window.deinit();
            var launch = WindowExtensionHost{ .runtime_host = window.workbench.extensionHostRuntimeHost() };
            const id = @import("../../services/extensions/common/extensions.zig").extension_service_id;
            const services = &window.workbench.services;
            try std.testing.expect(!services.has(id));
            const count = service.on_did_change_enabled_descriptions.listenerCount();
            const options = WindowExtensionHost.Options{ .service = service, .user_data_dir = ".", .runtime_dir = "absent" };
            {
                defer launch.detach();
                try launch.start(options);
                try launch.start(options);
                try std.testing.expect(service.restart_host != null);
                try std.testing.expectEqual(count + 1, service.on_did_change_enabled_descriptions.listenerCount());
                try std.testing.expect(services.get(id).?.value.instance == @as(*anyopaque, &launch.runtime.?.extension_api));
                try std.testing.expect(launch.runtime.?.pending_start == null);
                try std.testing.expect(launch.host == null);
            }
            try std.testing.expectEqual(count, service.on_did_change_enabled_descriptions.listenerCount());
            try std.testing.expect(service.restart_host == null);
            try std.testing.expect(!services.has(id));
        }

        test "Host integration: window disposal cancels pending catalog startup" {
            if (!@import("build_options").host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(root);
            const window = try TestWindow.init(allocator, io, &.{}, 80, 24);
            defer window.deinit();
            var launch = WindowExtensionHost{ .runtime_host = window.workbench.extensionHostRuntimeHost() };
            defer if (launch.host) |ext| ext.deinit();
            {
                defer launch.detach();
                try launch.start(.{
                    .service = null,
                    .catalog = &.{.{ .root = "host/test-fixtures/slow-startup", .identifier = "minecode.slow-startup", .is_builtin = false }},
                    .user_data_dir = root,
                    .runtime_dir = "host/dist",
                });
                try std.testing.expect(launch.fallback != null);
            }
            _ = window.workbench.window_events.dispatch(time_compat.milliTimestamp(io));
            try std.testing.expect(launch.fallback == null);
            try std.testing.expect(launch.host == null);
        }

        test "Host integration: host restart applies active removal without closing editors" {
            try verifyRestart(false);
        }

        test "Host integration: host restart can be requested by an extension" {
            try verifyRestart(true);
        }

        fn verifyRestart(from_extension: bool) !void {
            if (!@import("build_options").host_integration) return error.SkipZigTest;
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
            const abstract = @import("../../services/extensions/common/abstractExtensionService.zig");
            var launch = WindowExtensionHost{
                .runtime_host = workbench.extensionHostRuntimeHost(),
            };
            defer if (launch.host) |ext| ext.deinit();
            defer launch.detach();
            try launch.start(.{ .service = service, .user_data_dir = root, .runtime_dir = "host/dist" });
            const runtime = &launch.runtime.?;
            try std.testing.expect(runtime.pending_start != null);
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
                const original_host = launch.host.?;
                var vetoed = false;
                const listener = try runtime.on_will_stop.?.listenDisposable(&vetoed, struct {
                    fn veto(event: @import("../../services/extensions/common/extensions.zig").WillStopEvent, called: *bool) !void {
                        called.* = true;
                        event.veto(true);
                    }
                }.veto);
                try workbench.commands.execute("workbench.action.restartExtensionHost");
                try std.testing.expect(vetoed);
                try std.testing.expect(launch.host == original_host);
                try std.testing.expect(!runtime.restarting);
                listener.dispose();
                // Windows can reuse the closed child process handle. Observe the
                // replacement host's startup handshake before checking reactivation.
                var restarted = false;
                runtime.on_start_context = &restarted;
                runtime.on_start = struct {
                    fn complete(context: ?*anyopaque, started: bool, _: ?anyerror) void {
                        const success: *bool = @ptrCast(@alignCast(context.?));
                        success.* = started;
                    }
                }.complete;
                defer runtime.on_start = null;
                defer runtime.on_start_context = null;
                try tab.editor.insertText("dirty ");
                try workbench.commands.execute("fixture.active.command");
                const restart_deadline = time_compat.milliTimestamp(io) + 10_000;
                while (time_compat.milliTimestamp(io) < restart_deadline) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                    if (restarted and workbench.commands.get("fixture.active.command") != null) break;
                    time_compat.sleepMillis(io, 1);
                }
                try std.testing.expect(restarted);
                try std.testing.expect(launch.host != null);
                try std.testing.expect(!runtime.restarting);
                try std.testing.expect(workbench.commands.get("fixture.active.command") != null);
                try std.testing.expect(workbench.activeTab().? == tab);
                try std.testing.expect(tab.editor.document.isDirty());
            } else {
                try std.testing.expect(try service.setEnablement("fixture.active", .DisabledGlobally));
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                try std.testing.expectEqual(abstract.RuntimeInventory.Action.RestartExtensions, service.runtimeState("fixture.active").?);
                try service.restartExtensions();
                try std.testing.expect(launch.host == null);
                try std.testing.expect(service.getRuntimeStatus("fixture.active") == null);
                try std.testing.expect(workbench.commands.get("fixture.active.command") == null);
                try std.testing.expect(!workbench.configuration.?.registry.getConfigurationProperties().contains("fixture.active.enabled"));
                try std.testing.expect(workbench.activeTab().? == tab);
                try std.testing.expect(service.runtimeState("fixture.active") == null);
            }
        }

        test "Host integration: live language install during eager activation provides hover" {
            try verifyLiveInstall(.missing);
        }

        test "Host integration: live workspaceContains install activates before a file is opened" {
            try verifyLiveInstall(.literal);
        }

        test "Host integration: live workspaceContains glob install activates before a file is opened" {
            try verifyLiveInstall(.glob);
        }

        fn verifyLiveInstall(workspace_marker: enum { missing, literal, glob }) !void {
            if (!@import("build_options").host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "extensions/slow-startup");
            for ([_][]const u8{ "package.json", "extension.js" }) |name| {
                const source = try std.fs.path.join(allocator, &.{ "host/test-fixtures/slow-startup", name });
                defer allocator.free(source);
                const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, allocator, .limited(64 * 1024));
                defer allocator.free(bytes);
                const destination = try std.fs.path.join(allocator, &.{ "extensions/slow-startup", name });
                defer allocator.free(destination);
                try tmp.dir.writeFile(io, .{ .sub_path = destination, .data = bytes });
            }
            try tmp.dir.writeFile(io, .{ .sub_path = "editor.txt", .data = "startup\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "sample.live-startup", .data = "answer\n" });
            switch (workspace_marker) {
                .missing => {},
                .literal => try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" }),
                .glob => {
                    try tmp.dir.createDirPath(io, "project");
                    try tmp.dir.writeFile(io, .{ .sub_path = "project/config.marker", .data = "" });
                },
            }
            const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(root);
            const extension_dir = try std.fs.path.join(allocator, &.{ root, "extensions" });
            defer allocator.free(extension_dir);
            const editor_path = try std.fs.path.join(allocator, &.{ root, "editor.txt" });
            defer allocator.free(editor_path);
            const source_path = try std.fs.path.join(allocator, &.{ root, "sample.live-startup" });
            defer allocator.free(source_path);

            const enablement = try extensions_enablement.ExtensionEnablementService.init(allocator, null);
            defer enablement.deinit();
            const service = try extensions_service_mod.ExtensionsWorkbenchService.init(allocator, io, .{ .user_location = extension_dir, .enablement = enablement });
            defer service.deinit();
            const window = try TestWindow.initWithOptions(allocator, io, &.{editor_path}, 80, 24, .{ .initial_workspace_folders = &.{root} }, null);
            defer window.deinit();
            const workbench = window.workbench;
            workbench.setExtensionsService(service);
            try workbench.language_extensions.enable();
            const abstract = @import("../../services/extensions/common/abstractExtensionService.zig");
            const paths = try abstract.resolveEnabledPaths(allocator, io, service.enabledDescriptions(), "host/dist");
            defer abstract.freePaths(allocator, paths);
            const Extensions = @import("../../api/browser/extensionHostAdapter.zig").Extensions;
            var host: ?*Extensions = try Extensions.init(allocator, io, workbench.extensionHostServices(), paths, root, "host/dist");
            defer if (host) |ext| ext.deinit();
            var runtime: @import("../../electron-browser/extensionHostRuntime.zig").ExtensionHostRuntime = .{ .runtime_host = workbench.extensionHostRuntimeHost(), .service = service, .host = &host, .user_data_dir = root, .runtime_dir = "host/dist" };
            try runtime.attach();
            defer runtime.detach();

            // The real eager fixture registers its release command, then deliberately
            // waits indefinitely. The host is ready for RPC but its start reply has
            // not completed, exactly as when the browser guest is still starting.
            const startup_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (!host.?.commands_actor.?.registrations.contains("fixture.slowStartup.release") and time_compat.milliTimestamp(io) < startup_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            if (!host.?.commands_actor.?.registrations.contains("fixture.slowStartup.release")) return error.SlowActivationNotStarted;
            if (host.?.eager_start_request == null) return error.SlowActivationUnexpectedlyFinished;

            // Install into the same profile and fire the real workbench inventory
            // change event (the sidebar install's completion calls refresh too).
            try tmp.dir.createDirPath(io, "extensions/fixture-live-startup");
            try tmp.dir.writeFile(io, .{
                .sub_path = "extensions/fixture-live-startup/package.json",
                .data =
                \\{"name":"live-startup","publisher":"fixture","version":"1.0.0","engines":{"vscode":"*"},"main":"./main.js",
                \\"activationEvents":["workspaceContains:build.zig","workspaceContains:**/*.marker"],"contributes":{"languages":[{"id":"fixture-live-startup","extensions":[".live-startup"],"configuration":"./language-configuration.json"}]}}
                ,
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "extensions/fixture-live-startup/language-configuration.json", .data = "{}" });
            try tmp.dir.writeFile(io, .{
                .sub_path = "extensions/fixture-live-startup/main.js",
                .data =
                \\exports.activate = context => {
                \\  const vscode = require('vscode');
                \\  context.subscriptions.push(vscode.languages.registerHoverProvider('fixture-live-startup', {
                \\    provideHover() { return new vscode.Hover('Hover from live language extension', new vscode.Range(0, 0, 0, 6)); }
                \\  }));
                \\};
                ,
            });
            try service.refresh();
            if (service.findLocal("fixture.live-startup") == null) return error.LiveExtensionNotInstalled;
            const delta_deadline = time_compat.milliTimestamp(io) + 5_000;
            while (service.runtimeState("fixture.live-startup") != null and time_compat.milliTimestamp(io) < delta_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            if (service.runtimeState("fixture.live-startup") != null) return error.LiveExtensionDeltaNotAcknowledged;
            if (host.?.eager_start_request == null) return error.SlowActivationUnexpectedlyFinished;

            if (workspace_marker != .missing) {
                const deadline = time_compat.milliTimestamp(io) + 10_000;
                while (!host.?.activation_times.contains("fixture.live-startup") and time_compat.milliTimestamp(io) < deadline) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                    time_compat.sleepMillis(io, 10);
                }
                const activation = host.?.activation_times.get("fixture.live-startup") orelse return error.WorkspaceContainsNotActivated;
                try std.testing.expectEqualStrings(if (workspace_marker == .literal) "workspaceContains:build.zig" else "workspaceContains:**/*.marker", activation.activation_event);
                try std.testing.expect(!activation.startup);
            } else {
                try std.testing.expect(!host.?.activation_times.contains("fixture.live-startup"));
            }
            try workbench.openPath(source_path);
            const editor = workbench.activeTab().?.editor;
            try std.testing.expectEqualStrings("fixture-live-startup", editor.languageId());
            const provider_deadline = time_compat.milliTimestamp(io) + 10_000;
            // Wait for the extension activation acknowledgement before querying its provider.
            while (!host.?.activation_times.contains("fixture.live-startup") and time_compat.milliTimestamp(io) < provider_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            if (!host.?.activation_times.contains("fixture.live-startup")) return error.LiveLanguageExtensionNotActivated;
            if (!workbench.language_extensions.features.?.hover_provider.has(editor.model)) return error.LiveHoverProviderNotRegistered;
            const Position = @import("../../../editor/common/core/position.zig").Position;
            const providers = try workbench.language_extensions.features.?.hover_provider.ordered(allocator, editor.model, false);
            defer allocator.free(providers);
            // Upstream awaits the provider's promise. Exercise the asynchronous RPC
            // with normal window dispatch, not the legacy synchronous test harness
            // (which blocks window work and has a separate 750 ms timeout).
            const Hover = @import("../../../editor/common/languages.zig").Hover;
            const Probe = struct {
                done: bool = false,
                result: anyerror!?Hover = null,

                fn complete(context: *anyopaque, result: anyerror!?Hover) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.result = result;
                    self.done = true;
                }
            };
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var probe: Probe = .{};
            const request = providers[0].request_hover orelse return error.LiveHoverAsyncProviderMissing;
            const pending = try request(providers[0].context, arena.allocator(), editor.model.interface(), Position.init(1, 3), .None, null, .{ .context = &probe, .complete = Probe.complete });
            defer if (!probe.done) if (pending) |handle| handle.dispose();
            const response_deadline = time_compat.milliTimestamp(io) + 5_000;
            while (!probe.done and time_compat.milliTimestamp(io) < response_deadline) {
                _ = try workbench.window_events.dispatchChecked(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            if (!probe.done) return error.LiveHoverResponseTimeout;
            const response = (try probe.result) orelse return error.LiveHoverResponseMissing;
            try std.testing.expectEqualStrings("Hover from live language extension", response.contents[0].value);
            // Give the newly opened editor its first layout before invoking the
            // widget action, as the native rendering loop does.
            try editor.setCursorPosition(Position.init(1, 3));
            const watermark = @import("../../browser/parts/editor/editorGroupWatermark.zig");
            const surface = workbench.ui_window;
            try workbench.part.layoutEditorArea(false, watermark.Colors.fromTheme(workbench.theme_controller.theme_palette), workbench.watermarkShortcuts());
            try workbench.activeTab().?.view.paint();
            try surface.paintFrame();
            try workbench.commands.execute("editor.action.showHover");
            const HoverController = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const hover = editor.getInstantiatedContribution(HoverController).?;
            var found = false;
            const hover_deadline = time_compat.milliTimestamp(io) + 5_000;
            while (!found and time_compat.milliTimestamp(io) < hover_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                for (0..12) |i| if (hover.widget().getAccessibleWidgetContentAtIndex(i)) |content| {
                    found = found or std.mem.indexOf(u8, content, "Hover from live language extension") != null;
                };
                time_compat.sleepMillis(io, 10);
            }
            if (!found or !hover.isVisible()) return error.LiveHoverNotRendered;
            if (host.?.eager_start_request == null) return error.SlowActivationUnexpectedlyFinished;
            try workbench.commands.execute("fixture.slowStartup.release");
        }
    };
}
