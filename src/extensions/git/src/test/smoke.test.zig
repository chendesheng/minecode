// Port of the editor command cases in vscode/extensions/git/src/test/smoke.test.ts.
// The terminal uses its built-in Git provider and a temporary working tree.
// A text editor exercises the open-change/open-file round trip.
const std = @import("std");
const CommandArgument = @import("../../../../vs/platform/commands/common/commands.zig").CommandArgument;
const TestWindow = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow;

pub fn Tests(comptime Window: type, comptime factory: anytype, comptime git: type) type {
    return struct {
        test "Git smoke: opens diff editor by URI and returns to the working file" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
            if (!try git.runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "app.js", .data = "hello" });
            try tmp.dir.writeFile(io, .{ .sub_path = "other.js", .data = "other" });
            try std.testing.expect(try git.runGitTest(allocator, root, &.{ "add", "app.js", "other.js" }));
            try std.testing.expect(try git.runGitTest(allocator, root, &.{ "-c", "user.name=testuser", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "initial commit" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "app.js", .data = "hello world" });
            const path = try std.fs.path.join(allocator, &.{ root, "app.js" });
            defer allocator.free(path);
            const other = try std.fs.path.join(allocator, &.{ root, "other.js" });
            defer allocator.free(other);
            const window = try TestWindow(Window, factory).init(allocator, io, &.{other}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            try git.init(wb);

            try wb.commands.execute("git.stage");
            const repository = wb.git_extension.model.repository.?;
            try std.testing.expectEqual(0, repository.groups[1].resources.items.len);
            const uri = std.Uri{ .scheme = "file", .path = .{ .raw = path } };
            try std.testing.expect(try wb.commands.platform.executeWithArgument("git.openChange", CommandArgument.from(std.Uri, &uri)));
            try git.pumpDiffForTests(wb);
            const tab = wb.activeTab().?;
            const comparison = tab.diff orelse return error.MissingComparison;
            try std.testing.expectEqualStrings(path, comparison.model.modified_path);
            try std.testing.expectEqualStrings("Working Tree", comparison.model.modified_label);
            try comparison.widget.modified_editor.setSelection(.init(1, 2, 1, 5));
            try wb.commands.execute("git.openFile");
            const selection = wb.activeTab().?.editor.getSelection();
            try std.testing.expectEqual(2, selection.startColumn);
            try std.testing.expectEqual(5, selection.endColumn);
            try std.testing.expectEqualStrings(path, wb.activeTab().?.file_input.?.document.path);

            try wb.commands.execute("git.openChange");
            try git.pumpDiffForTests(wb);
            try std.testing.expectEqual(tab, wb.activeTab().?);
            const original = comparison.widget.original_editor.model.uri();
            try std.testing.expect(try wb.commands.platform.executeWithArgument("git.openFile", CommandArgument.from(std.Uri, &original)));
            try std.testing.expectEqualStrings(path, wb.activeTab().?.file_input.?.document.path);

            // No SCM selection. Resolve the active working file like the
            // no-argument keybinding commands in CommandCenter.
            try wb.commands.execute("git.stage");
            try std.testing.expectEqual(1, repository.groups[1].resources.items.len);
            try std.testing.expectEqual(0, repository.groups[2].resources.items.len);
            try wb.commands.execute("git.unstage");
            try std.testing.expectEqual(0, repository.groups[1].resources.items.len);
            try std.testing.expectEqual(1, repository.groups[2].resources.items.len);
        }
    };
}
