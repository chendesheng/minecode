// Mounted integration coverage for extensions/markdown-language-features/src/test/markdownEditorRename.test.ts.
// Exercises the Markdown language client through a mounted text editor.

const std = @import("std");
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const std_uri = @import("../../../../vs/base/common/stdUri.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: markdown extract rename command opens rename at the definition" {
            try checkMarkdownRename("[link][ref]\n\n[ref]: https://example.com\n", 1, 2, false);
        }

        test "Workbench: markdown rename reopens its target and converts UTF-16 columns" {
            // The emoji occupies two UTF-16 units but four UTF-8 bytes.
            try checkMarkdownRename("[link][ref]\n\n😀 [link][ref]\n\n[ref]: https://example.com\n", 10, "😀 [link][".len + 1, true);
        }

        fn checkMarkdownRename(contents: []const u8, character: i64, column: usize, switch_editor: bool) !void {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "extract.md", contents);
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();
            const tab = workbench.activeTab().?;
            try tab.ensureControllers();

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            const uri = try std_uri.resourceKey(scratch, tab.editor.model.uri());
            if (switch_editor) {
                const other = try seedFile(allocator, io, &tmp, "other.txt", "other");
                defer allocator.free(other);
                try workbench.openPath(other);
                try std.testing.expect(workbench.activeTab() != tab);
            }
            var arguments = std.json.Array.init(scratch);
            try arguments.append(.{ .string = try scratch.dupe(u8, uri) });
            var position: std.json.ObjectMap = .empty;
            try position.put(scratch, "line", .{ .integer = 2 });
            try position.put(scratch, "character", .{ .integer = character });
            try arguments.append(.{ .object = position });
            var value: std.json.Value = .{ .array = arguments };
            _ = try workbench.commands.platform.executeWithArgument(
                "vscodeMarkdownLanguageservice.rename",
                @import("../../../../vs/platform/commands/common/commands.zig").CommandArgument.from(std.json.Value, &value),
            );

            const deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (tab.editor.getSelection().positionLineNumber == 3) break;
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expect(workbench.activeTab() == tab);
            try std.testing.expectEqual(@as(usize, 3), tab.editor.getSelection().positionLineNumber);
            try std.testing.expectEqual(column, tab.editor.getSelection().positionColumn);
        }
    };
}
