// Mounted integration coverage for extensions/markdown-language-features/src/test/markdownEditorDiagnostics.test.ts.
// Exercises the Markdown language client through a mounted text editor.

const std = @import("std");
const Io = std.Io;
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: markdown validation publishes and clears markers" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(
                allocator,
                io,
                &tmp,
                "validate.md",
                "[bad][missing]\n\n# Head\n",
            );
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
            try workbench.language_extensions.enable();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try std.testing.expectEqualStrings("markdown", tab.editor.languageId());

            const configuration = @import("../../../../vs/platform/configuration/common/configuration.zig");
            try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = true }, configuration.ConfigurationTarget.USER);

            const deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                const stats = workbench.marker_service.getStatistics();
                if (stats.errors + stats.warnings > 0) break;
                time_compat.sleepMillis(io, 1);
            }
            const stats = workbench.marker_service.getStatistics();
            try std.testing.expect(stats.errors + stats.warnings > 0);

            try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = false }, configuration.ConfigurationTarget.USER);
            const clear_deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < clear_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                const cleared = workbench.marker_service.getStatistics();
                if (cleared.errors + cleared.warnings == 0) break;
                time_compat.sleepMillis(io, 1);
            }
            const cleared = workbench.marker_service.getStatistics();
            try std.testing.expectEqual(@as(usize, 0), cleared.errors + cleared.warnings);
        }

        test "Workbench: deinit with active markdown diagnostics unregisters marker listener before disposing panel" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "validate_deinit.md", "[bad][missing]\n\n# Head\n");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
            try workbench.language_extensions.enable();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();

            const configuration = @import("../../../../vs/platform/configuration/common/configuration.zig");
            try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = true }, configuration.ConfigurationTarget.USER);

            const deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                const stats = workbench.marker_service.getStatistics();
                if (stats.errors + stats.warnings > 0) break;
                time_compat.sleepMillis(io, 1);
            }
            const stats = workbench.marker_service.getStatistics();
            try std.testing.expect(stats.errors + stats.warnings > 0);
        }

        test "Workbench: watched markdown target change revalidates open document diagnostics" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(
                allocator,
                io,
                &tmp,
                "source.md",
                "[link](./target.md#beta)\n",
            );
            defer allocator.free(path);
            try tmp.dir.writeFile(io, .{ .sub_path = "target.md", .data = "# Beta\n" });

            var target_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const target_length = try tmp.dir.realPath(io, &target_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
            try workbench.language_extensions.enable();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try std.testing.expectEqualStrings("markdown", tab.editor.languageId());

            const configuration = @import("../../../../vs/platform/configuration/common/configuration.zig");
            try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = true }, configuration.ConfigurationTarget.USER);

            // Wait for the initial validation to settle with no markers.
            const initial_deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < initial_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                const stats = workbench.marker_service.getStatistics();
                if (stats.errors + stats.warnings == 0) break;
                time_compat.sleepMillis(io, 1);
            }
            {
                const stats = workbench.marker_service.getStatistics();
                try std.testing.expectEqual(@as(usize, 0), stats.errors + stats.warnings);
            }

            // Rewrite the linked target's heading and deliver the exact watcher event
            // shape the workspace watcher forwards.
            try tmp.dir.writeFile(io, .{ .sub_path = "target.md", .data = "# Gamma\n" });
            workbench.disk_resource_provider.emitFileChanges(&.{.{
                .type = .UPDATED,
                .resource = target_buffer[0..target_length],
            }});

            const revalidated_deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < revalidated_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                const stats = workbench.marker_service.getStatistics();
                if (stats.errors + stats.warnings > 0) break;
                time_compat.sleepMillis(io, 1);
            }
            const stats = workbench.marker_service.getStatistics();
            try std.testing.expect(stats.errors + stats.warnings > 0);

            // Clear the owned markers before teardown so closing the Markdown document
            // does not publish into a partially disposed panel part.
            try workbench.configuration_api.updateValue("markdown.validate.enabled", .{ .bool = false }, configuration.ConfigurationTarget.USER);
            const clear_deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < clear_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                const cleared = workbench.marker_service.getStatistics();
                if (cleared.errors + cleared.warnings == 0) break;
                time_compat.sleepMillis(io, 1);
            }
        }
    };
}
