// Port of the editor command cases in vscode/extensions/git/src/test/smoke.test.ts.
// The terminal uses its built-in Git provider and a temporary working tree.
// A text editor exercises the open-change/open-file round trip.
const std = @import("std");
const CommandArgument = @import("../../../../vs/platform/commands/common/commands.zig").CommandArgument;
const ui = @import("ui");
const builtin = @import("builtin");
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const Allocator = std.mem.Allocator;
const Range = @import("../../../../vs/editor/common/core/range.zig").Range;
const Tab = @import("../../../../vs/workbench/browser/parts/editor/editorPane.zig").Tab;
const FileEditorInput = @import("../../../../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const editor_factory = @import("../../../../vs/workbench/common/editor/editorFactory.zig");
const multi_diff_editor_mod = @import("../../../../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.zig");
const scm_common = @import("../../../../vs/workbench/contrib/scm/common/scm.zig");
const scm_history_view_mod = @import("../../../../vs/workbench/contrib/scm/browser/scmHistoryViewPane.zig");
const scm_view_mod = @import("../../../../vs/workbench/contrib/scm/browser/scmViewPane.zig");
const std_uri = @import("../../../../vs/base/common/stdUri.zig");
const window_fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");

pub fn Tests(comptime Host: type, comptime factory: anytype, comptime git_fixture: type, comptime window_helpers: type) type {
    const TestWindow = window_fixture.TestWindow(Host.TerminalWorkbench, factory);
    const clickStatusEntry = TestWindow.clickStatusEntry;
    const closeQuickAccess = TestWindow.closeQuickAccess;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const restoreContributions = TestWindow.restoreContributions;
    const runGitTest = git_fixture.runGitTest;
    const captureGitTest = git_fixture.captureGitTest;
    const pumpGitOperations = git_fixture.pumpGitOperations;
    const pumpSidebarForTests = window_helpers.pumpSidebarForTests;
    const Workbench = Host.TerminalWorkbench;
    const seedFile = window_fixture.seedFile;
    const expectLine = window_fixture.expectLine;
    const pumpDiffForTests = git_fixture.pumpDiffForTests;
    const pumpHistoryForTests = git_fixture.pumpHistoryForTests;
    const pumpOpenForTests = TestWindow.pumpOpenForTests;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const frameText = window_helpers.frameText;
    const cursorCell = Host.cursorCell;
    const renderFrame = Host.renderFrame;

    return struct {
        test "Git smoke: opens diff editor by URI and returns to the working file" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "app.js", .data = "hello" });
            try tmp.dir.writeFile(io, .{ .sub_path = "other.js", .data = "other" });
            try std.testing.expect(try runGitTest(allocator, root, &.{ "add", "app.js", "other.js" }));
            try std.testing.expect(try runGitTest(allocator, root, &.{ "-c", "user.name=testuser", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "initial commit" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "app.js", .data = "hello world" });
            const path = try std.fs.path.join(allocator, &.{ root, "app.js" });
            defer allocator.free(path);
            const other = try std.fs.path.join(allocator, &.{ root, "other.js" });
            defer allocator.free(other);
            const window = try TestWindow.init(allocator, io, &.{other}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            try git_fixture.init(wb);

            try wb.commands.execute("git.stage");
            const repository = wb.workspace_extensions.git.model.repository.?;
            try std.testing.expectEqual(0, repository.groups[1].resources.items.len);
            const uri = std.Uri{ .scheme = "file", .path = .{ .raw = path } };
            try std.testing.expect(try wb.commands.platform.executeWithArgument("git.openChange", CommandArgument.from(std.Uri, &uri)));
            try git_fixture.pumpDiffForTests(wb);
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
            try git_fixture.pumpDiffForTests(wb);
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

        fn gitFileUrl(allocator: Allocator, path: []const u8) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, "file://");
            if (builtin.os.tag == .windows and path.len > 1 and path[1] == ':') try out.append(allocator, '/');
            for (path) |byte| try out.append(allocator, if (byte == '\\') '/' else byte);
            return out.toOwnedSlice(allocator);
        }

        fn pumpStatusForTests(workbench: anytype, repository: anytype, at: i64) !void {
            const deadline = time_compat.milliTimestamp(std.testing.io) + 20_000;
            while (repository.status_job == null and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(at);
                if (repository.status_job == null) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            try std.testing.expect(repository.status_job != null);
            while (repository.status_job != null and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(at);
                if (repository.status_job != null) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            try std.testing.expect(repository.status_job == null);
        }

        /// Asserts that the local branch HEAD is the bare remote's `refs/heads/main`,
        /// proving a sync pushed the local commit.
        fn expectRemoteAtHead(allocator: Allocator, local_root: []const u8, remote_root: []const u8) !void {
            const head = try captureGitTest(allocator, local_root, &.{ "rev-parse", "HEAD" });
            defer if (head) |value| allocator.free(value);
            const pushed = try captureGitTest(allocator, remote_root, &.{ "rev-parse", "refs/heads/main" });
            defer if (pushed) |value| allocator.free(value);
            try std.testing.expect(head != null and pushed != null);
            try std.testing.expectEqualStrings(
                std.mem.trim(u8, head.?, " \t\r\n"),
                std.mem.trim(u8, pushed.?, " \t\r\n"),
            );
        }

        test "Workbench: git status bar checkout switches branches and honors sync enablement" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            // Do not depend on the host's `init.defaultBranch`.
            _ = try runGitTest(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            _ = try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "branch", "feature" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "checkout", "feature" })) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "feature\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "feature" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "checkout", "main" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "remote", "add", "origin", "file:///tmp/minecode-origin.git" })) return error.SkipZigTest;

            const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try restoreContributions(workbench);
            const settings = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);

            const first = workbench.statusbar.main_part.model.findEntry("status.scm.0") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(std.mem.indexOf(u8, first.item.text(), "main") != null);
            try std.testing.expect(first.item.entry.tooltip != null);
            try std.testing.expect(workbench.statusbar.main_part.model.findEntry("status.scm.1") != null);

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            const initial_status_row = try workbench.ui_window.grid().rowText(allocator, workbench.statusbar.main_part.rect.y.snap());
            defer allocator.free(initial_status_row);
            try std.testing.expect(std.mem.indexOf(u8, initial_status_row, "\u{2387} main") != null);
            try std.testing.expect(std.mem.indexOf(u8, initial_status_row, "\u{21e7}") != null);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.0"));
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            var feature_index: ?usize = null;
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.id, "ref:local:feature")) {
                    feature_index = index;
                    break;
                }
            }
            picker.setActiveIndex(feature_index orelse return error.TestExpectedCheckoutItem);
            picker.accept();
            try pumpGitOperations(workbench);

            const provider = workbench.workspace_extensions.git.model.repository.?;
            try std.testing.expectEqualStrings("feature", provider.repository.stateRef().head.?.ref.name.?);
            const refreshed = workbench.statusbar.main_part.model.findEntry("status.scm.0") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(std.mem.indexOf(u8, refreshed.item.text(), "feature") != null);

            // git.branchProtection marks the protected branch with the lock codicon in
            // the status entry and the lock glyph in the checkout picker.
            var protected_branches = std.json.Array.init(allocator);
            defer protected_branches.deinit();
            try protected_branches.append(.{ .string = "feature" });
            try workbench.setUserConfigurationValue("git.branchProtection", .{ .array = protected_branches });
            const protected_entry = workbench.statusbar.main_part.model.findEntry("status.scm.0") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(std.mem.startsWith(u8, protected_entry.item.text(), "$(lock)"));
            try renderFrame(workbench, &frame.writer);
            const protected_row = try workbench.ui_window.grid().rowText(allocator, workbench.statusbar.main_part.rect.y.snap());
            defer allocator.free(protected_row);
            try std.testing.expect(std.mem.indexOf(u8, protected_row, "\u{26bf} feature") != null);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.0"));
            var protected_index: ?usize = null;
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.id, "ref:local:feature")) {
                    protected_index = index;
                    break;
                }
            }
            try std.testing.expect(protected_index != null);
            try std.testing.expect(std.mem.startsWith(u8, picker.items.items[protected_index.?].item.label, "\u{26BF}"));
            try closeQuickAccess(workbench);
            try std.testing.expect(!workbench.quick_access.inputService().pickerRef().isVisible());
            var no_protected_branches = std.json.Array.init(allocator);
            defer no_protected_branches.deinit();
            try workbench.setUserConfigurationValue("git.branchProtection", .{ .array = no_protected_branches });

            // A dirty worktree asks for the upstream recovery choice; "Stash &
            // Checkout" stores the changes, switches branches and keeps them in the
            // stash. Keep the content length different from the checked-out file so
            // the index cannot treat the write as racily clean.
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "local change\n" });
            // Let git refresh the index stat cache and prove the worktree is dirty
            // before asking for the checkout that must fail.
            const dirty_status = try captureGitTest(allocator, root, &.{ "status", "--porcelain" });
            defer if (dirty_status) |value| allocator.free(value);
            try std.testing.expect(dirty_status != null);
            try std.testing.expect(std.mem.indexOf(u8, dirty_status.?, "a.txt") != null);
            // The same checkout must be refused by the CLI and by the Git delegate
            // before the UI command runs; both leave HEAD on the feature branch.
            try std.testing.expect((try captureGitTest(allocator, root, &.{ "checkout", "-q", "main" })) == null);
            try std.testing.expectError(error.DirtyWorkTree, if (provider.git) |git| git.checkout(provider.root, "main", .{}) else error.NoGit);
            try renderFrame(workbench, &frame.writer);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.0"));
            try std.testing.expect(picker.isVisible());
            var main_index: ?usize = null;
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.id, "ref:local:main")) {
                    main_index = index;
                    break;
                }
            }
            picker.setActiveIndex(main_index orelse return error.TestExpectedCheckoutItem);
            picker.accept();
            try pumpGitOperations(workbench);
            if (!workbench.isDialogOpen()) {
                const hint = workbench.statusbar.main_part.model.findEntry("workbench.hint");
                std.debug.print("checkout recovery hint: [{s}]\n", .{if (hint) |entry| entry.item.text() else "<none>"});
            }
            try std.testing.expect(workbench.isDialogOpen());
            const recovery_dialog = workbench.dialog_handler.current orelse return error.TestExpectedDialog;
            try std.testing.expectEqualStrings("Your local changes would be overwritten by checkout.", recovery_dialog.message);
            try std.testing.expectEqualStrings("Stash & Checkout", recovery_dialog.buttons[0]);
            try std.testing.expectEqualStrings("Migrate Changes", recovery_dialog.buttons[1]);
            try std.testing.expectEqualStrings("Force Checkout", recovery_dialog.buttons[2]);
            var stash_enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&stash_enter);
            try std.testing.expect(stash_enter.default_prevented);
            try pumpGitOperations(workbench);
            try std.testing.expect(!workbench.isDialogOpen());
            try std.testing.expectEqualStrings("main", provider.repository.stateRef().head.?.ref.name.?);
            const stash_list = try captureGitTest(allocator, root, &.{ "stash", "list" });
            defer if (stash_list) |value| allocator.free(value);
            try std.testing.expect(stash_list != null);
            try std.testing.expect(std.mem.trim(u8, stash_list.?, " \t\r\n").len > 0);

            // Typing a name and picking "Create new branch..." creates and checks out
            // the branch named by the typed filter text.
            try renderFrame(workbench, &frame.writer);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.0"));
            try picker.setValue("created");
            var create_index: ?usize = null;
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.id, "command:create-branch")) {
                    create_index = index;
                    break;
                }
            }
            picker.setActiveIndex(create_index orelse return error.TestExpectedCreateBranchItem);
            picker.accept();
            try pumpGitOperations(workbench);
            try std.testing.expectEqualStrings("created", provider.repository.stateRef().head.?.ref.name.?);

            // "Checkout detached..." reopens the picker without command items and
            // without tags, then checks out the selected ref's commit detached.
            try renderFrame(workbench, &frame.writer);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.0"));
            var detached_index: ?usize = null;
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.id, "command:checkout-detached")) {
                    detached_index = index;
                    break;
                }
            }
            picker.setActiveIndex(detached_index orelse return error.TestExpectedDetachedItem);
            picker.accept();
            try std.testing.expect(picker.isVisible());
            var detached_ref_index: ?usize = null;
            var detached_commit: ?[]const u8 = null;
            for (picker.items.items, 0..) |item, index| {
                if (item != .item) continue;
                try std.testing.expect(!std.mem.startsWith(u8, item.item.id, "command:"));
                if (!std.mem.startsWith(u8, item.item.id, "ref:detached:")) continue;
                detached_ref_index = index;
                detached_commit = item.item.id["ref:detached:".len..];
                break;
            }
            const expected_commit = try allocator.dupe(u8, detached_commit orelse return error.TestExpectedDetachedRef);
            defer allocator.free(expected_commit);
            picker.setActiveIndex(detached_ref_index.?);
            picker.accept();
            try pumpGitOperations(workbench);
            const detached_head = provider.repository.stateRef().head orelse return error.TestExpectedHead;
            try std.testing.expect(detached_head.ref.name == null);
            try std.testing.expectEqualStrings(expected_commit, detached_head.ref.commit.?);

            try workbench.setUserConfigurationValue("git.enableStatusBarSync", .{ .bool = false });
            try std.testing.expect(workbench.statusbar.main_part.model.findEntry("status.scm.1") == null);
            try workbench.setUserConfigurationValue("git.enableStatusBarSync", .{ .bool = true });
            try std.testing.expect(workbench.statusbar.main_part.model.findEntry("status.scm.1") != null);
        }

        test "Workbench: git status bar sync pulls the upstream and clears behind count" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];

            const remote_root = try std.fs.path.join(allocator, &.{ root, "origin.git" });
            defer allocator.free(remote_root);
            const local_root = try std.fs.path.join(allocator, &.{ root, "local" });
            defer allocator.free(local_root);
            const other_root = try std.fs.path.join(allocator, &.{ root, "other" });
            defer allocator.free(other_root);
            if (!try runGitTest(allocator, root, &.{ "init", "--bare", remote_root })) return error.SkipZigTest;
            // Point the bare remote at the branch the test pushes, so `git clone`
            // does not depend on the host's `init.defaultBranch`.
            _ = try runGitTest(allocator, remote_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            if (!try runGitTest(allocator, root, &.{ "init", local_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, local_root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.email", "test@example.com" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "pull.rebase", "false" });
            _ = try runGitTest(allocator, local_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "local\n" });
            if (!try runGitTest(allocator, local_root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            const remote_url = try gitFileUrl(allocator, remote_root);
            defer allocator.free(remote_url);
            if (!try runGitTest(allocator, local_root, &.{ "remote", "add", "origin", remote_url })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "push", "-u", "origin", "main" })) return error.SkipZigTest;

            if (!try runGitTest(allocator, root, &.{ "clone", remote_url, other_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, other_root, &.{ "config", "user.name", "Other User" });
            _ = try runGitTest(allocator, other_root, &.{ "config", "user.email", "other@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "other/b.txt", .data = "remote\n" });
            if (!try runGitTest(allocator, other_root, &.{ "add", "b.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, other_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "remote change" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, other_root, &.{ "push", "origin", "main" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "fetch", "origin" })) return error.SkipZigTest;

            const path = try std.fs.path.join(allocator, &.{ local_root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try restoreContributions(workbench);
            const settings = try std.fs.path.join(allocator, &.{ local_root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(local_root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);
            try workbench.setUserConfigurationValue("git.confirmSync", .{ .bool = false });

            const provider = workbench.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            try std.testing.expectEqual(@as(usize, 1), provider.repository.stateRef().head.?.behind.?);
            const sync_entry = workbench.statusbar.main_part.model.findEntry("status.scm.1") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(std.mem.indexOf(u8, sync_entry.item.text(), "1\u{2193}") != null);

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.1"));
            try pumpGitOperations(workbench);

            const head = try captureGitTest(allocator, local_root, &.{ "rev-parse", "HEAD" });
            defer if (head) |value| allocator.free(value);
            const upstream = try captureGitTest(allocator, local_root, &.{ "rev-parse", "refs/remotes/origin/main" });
            defer if (upstream) |value| allocator.free(value);
            try std.testing.expect(head != null and upstream != null);
            try std.testing.expectEqualStrings(std.mem.trim(u8, upstream.?, " \t\r\n"), std.mem.trim(u8, head.?, " \t\r\n"));
            try std.testing.expect(provider.repository.stateRef().head.?.behind.? == 0);

            // Repeated equivalent refreshes recycle Git's command-string arenas.
            // Verify the actual status surface still renders the sync icon when the
            // next status changes the checkout label's length.
            try workbench.setUserConfigurationValue("workbench.iconMode", .{ .string = "plain" });
            for (0..6) |index| {
                if (index == 3) try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "modified\n" });
                try provider.refresh();
                const entry = workbench.statusbar.main_part.model.findEntry("status.scm.1") orelse return error.TestExpectedStatusEntry;
                try std.testing.expectEqualStrings("$(sync)", entry.item.text());
                try renderFrame(workbench, &frame.writer);
                const row = try workbench.ui_window.grid().rowText(allocator, workbench.statusbar.main_part.rect.y.snap());
                defer allocator.free(row);
                try std.testing.expect(std.mem.indexOf(u8, row, "\u{21bb}") != null);
            }
        }

        test "Workbench: git sync pushes commits created outside the workbench from both entries" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];

            const remote_root = try std.fs.path.join(allocator, &.{ root, "origin.git" });
            defer allocator.free(remote_root);
            const local_root = try std.fs.path.join(allocator, &.{ root, "local" });
            defer allocator.free(local_root);
            if (!try runGitTest(allocator, root, &.{ "init", "--bare", remote_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, remote_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            if (!try runGitTest(allocator, root, &.{ "init", local_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, local_root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.email", "test@example.com" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "pull.rebase", "false" });
            _ = try runGitTest(allocator, local_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "one\n" });
            if (!try runGitTest(allocator, local_root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            const remote_url = try gitFileUrl(allocator, remote_root);
            defer allocator.free(remote_url);
            if (!try runGitTest(allocator, local_root, &.{ "remote", "add", "origin", remote_url })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "push", "-u", "origin", "main" })) return error.SkipZigTest;

            const path = try std.fs.path.join(allocator, &.{ local_root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try restoreContributions(workbench);
            const settings = try std.fs.path.join(allocator, &.{ local_root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(local_root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);
            try workbench.setUserConfigurationValue("git.confirmSync", .{ .bool = false });

            const provider = workbench.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            try std.testing.expectEqual(@as(usize, 0), provider.repository.stateRef().head.?.ahead.?);

            // A commit created by the git CLI while the workbench is open must be
            // reflected by the status bar ahead count and the SCM action button.
            try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "one\ntwo\n" });
            if (!try runGitTest(allocator, local_root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "external" })) return error.SkipZigTest;
            workbench.scm.refreshActiveRepository();
            try std.testing.expectEqual(@as(usize, 1), provider.repository.stateRef().head.?.ahead.?);

            const sync_entry = workbench.statusbar.main_part.model.findEntry("status.scm.1") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(std.mem.indexOf(u8, sync_entry.item.text(), "1\u{2191}") != null);
            try std.testing.expect(sync_entry.item.entry.command != null);
            try std.testing.expectEqualStrings("git.sync", sync_entry.item.entry.command.?.id);

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            const status_row = try workbench.ui_window.grid().rowText(allocator, workbench.statusbar.main_part.rect.y.snap());
            defer allocator.free(status_row);
            try std.testing.expect(std.mem.indexOf(u8, status_row, "1\u{2191}") != null);

            // The status bar sync entry pushes the external commit.
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.1"));
            try pumpGitOperations(workbench);
            try std.testing.expectEqual(@as(usize, 0), provider.repository.stateRef().head.?.ahead.?);
            try expectRemoteAtHead(allocator, local_root, remote_root);

            // The SCM "Sync Changes" button pushes the next external commit.
            try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "one\ntwo\nthree\n" });
            if (!try runGitTest(allocator, local_root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "external again" })) return error.SkipZigTest;
            workbench.scm.refreshActiveRepository();
            try std.testing.expectEqual(@as(usize, 1), provider.repository.stateRef().head.?.ahead.?);

            try std.testing.expect(try workbench.showActivityById("scm"));
            try renderFrame(workbench, &frame.writer);
            const body = workbench.scm.container.?.bodyRect("changes") orelse return error.TestExpectedChangesBody;
            try std.testing.expectEqualStrings("git.sync", provider.base.action_button.?.get().?.command.id);

            // Click the rendered action-button row, like a pointer press on the SCM
            // button; the button maps to the active branch action (sync here).
            var row_y = body.y.snap();
            const body_bottom = row_y + body.h.snap();
            const click_y = while (row_y < body_bottom) : (row_y += 1) {
                const row = try workbench.ui_window.grid().rowText(allocator, row_y);
                defer allocator.free(row);
                if (std.mem.indexOf(u8, row, "Sync Changes") != null) break row_y;
            } else return error.TestExpectedSyncButton;
            const click = ui.MouseEvent{ .kind = .down, .x = body.x.snap() + 3, .y = click_y, .button = .left };
            try dispatchWindowPointer(workbench, click);
            try pumpGitOperations(workbench);

            const completed_button = provider.base.action_button.?.get().?;
            try std.testing.expectEqualStrings("git.commit", completed_button.command.id);
            try std.testing.expect(!completed_button.enabled);
            try std.testing.expectEqual(@as(usize, 0), provider.repository.stateRef().head.?.ahead.?);
            try expectRemoteAtHead(allocator, local_root, remote_root);
        }

        test "Workbench: git sync waits for a silent slow push" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];

            const remote_root = try std.fs.path.join(allocator, &.{ root, "origin.git" });
            defer allocator.free(remote_root);
            const local_root = try std.fs.path.join(allocator, &.{ root, "local" });
            defer allocator.free(local_root);
            if (!try runGitTest(allocator, root, &.{ "init", "--bare", remote_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, remote_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            if (!try runGitTest(allocator, root, &.{ "init", local_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, local_root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.email", "test@example.com" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "pull.rebase", "false" });
            _ = try runGitTest(allocator, local_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "one\n" });
            if (!try runGitTest(allocator, local_root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            const remote_url = try gitFileUrl(allocator, remote_root);
            defer allocator.free(remote_url);
            if (!try runGitTest(allocator, local_root, &.{ "remote", "add", "origin", remote_url })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "push", "-u", "origin", "main" })) return error.SkipZigTest;

            // A pre-push hook runs silently for longer than the read deadline. Real
            // network pushes are silent for the same reason (stderr is a pipe, so git
            // suppresses transfer progress) and must not be killed mid-transfer.
            const hook_dir = try std.fs.path.join(allocator, &.{ local_root, ".git", "hooks" });
            defer allocator.free(hook_dir);
            const hook_path = try std.fs.path.join(allocator, &.{ hook_dir, "pre-push" });
            defer allocator.free(hook_path);
            // A relative marker path and POSIX shell builtins keep the script portable
            // to Git for Windows, which runs shebang hooks with its bundled `sh`.
            // Windows' `ping` is the fallback when that shell exposes no `sleep`.
            const hook_script = "#!/bin/sh\nexec >/dev/null 2>&1\necho ran > .git/push-hook-ran\nsleep 6 2>/dev/null || ping -n 7 127.0.0.1\n";
            {
                // Close the handle before Git runs the hook (no sharing or ETXTBSY
                // window) and only chmod where the platform has an executable bit.
                var hook_file = try std.Io.Dir.createFileAbsolute(io, hook_path, .{ .truncate = true });
                defer hook_file.close(io);
                try hook_file.writeStreamingAll(io, hook_script);
                if (std.Io.File.Permissions.has_executable_bit) {
                    try hook_file.setPermissions(io, std.Io.File.Permissions.executable_file);
                }
            }

            const path = try std.fs.path.join(allocator, &.{ local_root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try restoreContributions(workbench);
            const settings = try std.fs.path.join(allocator, &.{ local_root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(local_root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);
            try workbench.setUserConfigurationValue("git.confirmSync", .{ .bool = false });

            const provider = workbench.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "one\ntwo\n" });
            if (!try runGitTest(allocator, local_root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "external" })) return error.SkipZigTest;
            workbench.scm.refreshActiveRepository();
            try std.testing.expectEqual(@as(usize, 1), provider.repository.stateRef().head.?.ahead.?);

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.1"));

            const deadline = time_compat.milliTimestamp(std.testing.io) + 30_000;
            while (provider.hasPendingOperations()) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (!provider.hasPendingOperations()) break;
                try std.testing.expect(time_compat.milliTimestamp(std.testing.io) < deadline);
                std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
            }

            // The slow hook completed, the operation was not aborted, and the push
            // landed instead of surfacing `Sync failed: Timeout`.
            try std.testing.expect(provider.repository.stateRef().head.?.ahead.? == 0);
            try expectRemoteAtHead(allocator, local_root, remote_root);
            const marker = try std.fs.path.join(allocator, &.{ local_root, ".git", "push-hook-ran" });
            defer allocator.free(marker);
            try std.testing.expect((std.Io.Dir.cwd().statFile(io, marker, .{}) catch null) != null);
            if (workbench.statusbar.main_part.model.findEntry("workbench.hint")) |hint| {
                try std.testing.expect(std.mem.indexOf(u8, hint.item.text(), "Sync failed") == null);
            }
        }

        test "Workbench: git sync warns when the branch might have been rebased" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];

            const remote_root = try std.fs.path.join(allocator, &.{ root, "origin.git" });
            defer allocator.free(remote_root);
            const local_root = try std.fs.path.join(allocator, &.{ root, "local" });
            defer allocator.free(local_root);
            if (!try runGitTest(allocator, root, &.{ "init", "--bare", remote_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, remote_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            if (!try runGitTest(allocator, root, &.{ "init", local_root })) return error.SkipZigTest;
            _ = try runGitTest(allocator, local_root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, local_root, &.{ "config", "user.email", "test@example.com" });
            _ = try runGitTest(allocator, local_root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            try tmp.dir.writeFile(io, .{ .sub_path = "local/a.txt", .data = "local\n" });
            if (!try runGitTest(allocator, local_root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            const remote_url = try gitFileUrl(allocator, remote_root);
            defer allocator.free(remote_url);
            if (!try runGitTest(allocator, local_root, &.{ "remote", "add", "origin", remote_url })) return error.SkipZigTest;
            if (!try runGitTest(allocator, local_root, &.{ "push", "-u", "origin", "main" })) return error.SkipZigTest;
            // Amending leaves a commit whose patch is already upstream, which is what
            // `git log --cherry` reports as a possibly rebased branch.
            if (!try runGitTest(allocator, local_root, &.{ "-c", "commit.gpgsign=false", "commit", "--amend", "-m", "amended" })) return error.SkipZigTest;
            const amended_head = try captureGitTest(allocator, local_root, &.{ "rev-parse", "HEAD" });
            defer if (amended_head) |value| allocator.free(value);
            try std.testing.expect(amended_head != null);

            const path = try std.fs.path.join(allocator, &.{ local_root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try restoreContributions(workbench);
            const settings = try std.fs.path.join(allocator, &.{ local_root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(local_root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);
            try workbench.setUserConfigurationValue("git.confirmSync", .{ .bool = false });

            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.1"));
            try pumpGitOperations(workbench);
            try std.testing.expect(workbench.isDialogOpen());
            const dialog = workbench.dialog_handler.current orelse return error.TestExpectedDialog;
            try std.testing.expectEqualStrings("It looks like the current branch \"main\" might have been rebased. Are you sure you still want to pull into it?", dialog.message);
            try std.testing.expectEqualStrings("Always Pull", dialog.buttons[0]);
            try std.testing.expectEqualStrings("Pull", dialog.buttons[1]);
            try std.testing.expectEqualStrings("Don't Pull", dialog.buttons[2]);

            // Don't Pull aborts without moving HEAD.
            var move_right = ui.KeyEvent{ .key = .right };
            workbench.ui_window.document().dispatchEvent(&move_right);
            try std.testing.expect(move_right.default_prevented);
            workbench.ui_window.document().dispatchEvent(&move_right);
            try std.testing.expect(move_right.default_prevented);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try std.testing.expect(!workbench.isDialogOpen());
            const head_after = try captureGitTest(allocator, local_root, &.{ "rev-parse", "HEAD" });
            defer if (head_after) |value| allocator.free(value);
            try std.testing.expect(head_after != null);
            try std.testing.expectEqualStrings(std.mem.trim(u8, amended_head.?, " \t\r\n"), std.mem.trim(u8, head_after.?, " \t\r\n"));

            // git.ignoreRebaseWarning skips the warning entirely.
            try workbench.setUserConfigurationValue("git.ignoreRebaseWarning", .{ .bool = true });
            try renderFrame(workbench, &frame.writer);
            try std.testing.expect(try clickStatusEntry(workbench, "status.scm.1"));
            try pumpGitOperations(workbench);
            try std.testing.expect(!workbench.isDialogOpen());
        }

        test "Workbench: git commit dialogs cover smart commit, empty commit and signoff" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            _ = try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;

            const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            const settings = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.scm.mount();
            try git_fixture.init(workbench);

            const scm_repository = workbench.scm.service_api.?.repositories()[0];

            try std.testing.expectEqualStrings("git.commit", scm_repository.provider.accept_input_command.?.id);
            try std.testing.expect(scm_repository.provider.execute_command != null);
            // An unstaged change with no staged changes asks for smart commit.
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "changed\n" });
            workbench.scm.refreshActiveRepository();
            scm_repository.input.setValue("smart", false);
            try std.testing.expect(workbench.scm.changes.?.commitInput());
            try std.testing.expect(workbench.isDialogOpen());
            const smart_dialog = workbench.dialog_handler.current orelse return error.TestExpectedDialog;
            try std.testing.expect(std.mem.indexOf(u8, smart_dialog.message, "There are no staged changes to commit.") != null);
            try std.testing.expectEqualStrings("Yes", smart_dialog.buttons[0]);
            try std.testing.expectEqualStrings("Always", smart_dialog.buttons[1]);
            try std.testing.expectEqualStrings("Never", smart_dialog.buttons[2]);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try pumpGitOperations(workbench);
            try std.testing.expect(!workbench.isDialogOpen());
            const smart_subject = try captureGitTest(allocator, root, &.{ "log", "-1", "--format=%s" });
            defer if (smart_subject) |value| allocator.free(value);
            try std.testing.expectEqualStrings("smart", std.mem.trim(u8, smart_subject.?, " \t\r\n"));
            const smart_status = try captureGitTest(allocator, root, &.{ "status", "--porcelain" });
            defer if (smart_status) |value| allocator.free(value);
            try std.testing.expectEqualStrings("", std.mem.trim(u8, smart_status.?, " \t\r\n"));

            // A clean worktree offers the Create Empty Commit prompt.
            workbench.scm.refreshActiveRepository();
            scm_repository.input.setValue("empty", false);
            try std.testing.expect(workbench.scm.changes.?.commitInput());
            try std.testing.expect(workbench.isDialogOpen());
            const empty_dialog = workbench.dialog_handler.current orelse return error.TestExpectedDialog;
            try std.testing.expectEqualStrings("There are no changes to commit.", empty_dialog.message);
            try std.testing.expectEqualStrings("Create Empty Commit", empty_dialog.buttons[0]);
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            try pumpGitOperations(workbench);
            try std.testing.expect(!workbench.isDialogOpen());
            const empty_subject = try captureGitTest(allocator, root, &.{ "log", "-1", "--format=%s" });
            defer if (empty_subject) |value| allocator.free(value);
            try std.testing.expectEqualStrings("empty", std.mem.trim(u8, empty_subject.?, " \t\r\n"));

            // git.alwaysSignOff appends the trailer without a prompt.
            try workbench.setUserConfigurationValue("git.enableSmartCommit", .{ .bool = true });
            try workbench.setUserConfigurationValue("git.alwaysSignOff", .{ .bool = true });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "signed\n" });
            workbench.scm.refreshActiveRepository();
            scm_repository.input.setValue("signed", false);
            try std.testing.expect(workbench.scm.changes.?.commitInput());
            try pumpGitOperations(workbench);
            try std.testing.expect(!workbench.isDialogOpen());
            const signed_body = try captureGitTest(allocator, root, &.{ "log", "-1", "--format=%B" });
            defer if (signed_body) |value| allocator.free(value);
            try std.testing.expect(std.mem.indexOf(u8, signed_body.?, "Signed-off-by: Test User <test@example.com>") != null);
        }

        test "Workbench: cancelling a running Git operation stops it and clears state" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            _ = try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            // Hosted runners may configure signing globally; the fixture needs the
            // repository's own commit and hook to run.
            _ = try runGitTest(allocator, root, &.{ "config", "commit.gpgsign", "false" });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "staged\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            // A slow pre-commit hook keeps the commit operation running until the
            // test cancels it. Windows uses the immediate-cancel path below instead:
            // terminating a blocked Git child and its inherited pipe handles is not
            // deterministic there, so the Windows run covers the operation state
            // transition without a live process.
            const hook_dir = try std.fs.path.join(allocator, &.{ root, ".git", "hooks" });
            defer allocator.free(hook_dir);
            const hook_path = try std.fs.path.join(allocator, &.{ hook_dir, "pre-commit" });
            defer allocator.free(hook_path);
            if (builtin.os.tag != .windows) {
                // Some hosted images set a global hooks path; pin this repository's
                // hooks.
                _ = try runGitTest(allocator, root, &.{ "config", "core.hooksPath", hook_dir });
                // Close the handle before Git execs the hook: Linux returns ETXTBSY
                // ("Text file busy") while a script is still open for writing.
                var hook_file = try std.Io.Dir.createFileAbsolute(io, hook_path, .{ .truncate = true });
                defer hook_file.close(io);
                try hook_file.writeStreamingAll(io, "#!/bin/sh\ntouch .git/cancel-started\nexec >/dev/null 2>&1\nsleep 30\n");
                // `Dir.setFilePermissions` has no Windows implementation in Zig 0.17,
                // while the file-handle variant is portable. Windows has no executable
                // bit (Git runs shebang hooks directly); POSIX gets the 0o755 bit here.
                try hook_file.setPermissions(io, std.Io.File.Permissions.executable_file);
            }

            const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try restoreContributions(workbench);
            const settings = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.scm.mount();
            try git_fixture.init(workbench);
            const keys = workbench.context_keys.interface();

            const provider = workbench.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            const scm_repository = workbench.scm.service_api.?.repositories()[0];
            scm_repository.input.setValue("slow commit", false);
            try std.testing.expect(workbench.scm.changes.?.commitInput());
            try std.testing.expect(provider.isCommitRunning());
            try std.testing.expect(keys.getContextKeyValue("operationInProgress").boolean);
            const running_entry = workbench.statusbar.main_part.model.findEntry("status.scm.0") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(running_entry.item.entry.command == null);
            try std.testing.expect(std.mem.indexOf(u8, running_entry.item.entry.tooltip.?, "Committing Changes...") != null);

            if (builtin.os.tag == .windows) {
                try workbench.commands.execute("git.cancelOperation");
                try pumpGitOperations(workbench);
                try std.testing.expect(!provider.isCommitRunning());
                try std.testing.expect(!keys.getContextKeyValue("operationInProgress").boolean);
                const subject = try captureGitTest(allocator, root, &.{ "log", "-1", "--format=%s" });
                defer if (subject) |value| allocator.free(value);
                try std.testing.expect(subject != null);
                try std.testing.expectEqualStrings("initial", std.mem.trim(u8, subject.?, " \t\r\n"));
                return;
            }

            // Wait until the pre-commit hook is actually running, then cancel. The
            // WorkerIo cancellation aborts the process wait and `std.process.run`'s
            // deferred `child.kill` terminates the Git process.
            const marker = try std.fs.path.join(allocator, &.{ root, ".git", "cancel-started" });
            defer allocator.free(marker);
            const start_deadline = time_compat.milliTimestamp(std.testing.io) + 15_000;
            var started = false;
            while (time_compat.milliTimestamp(std.testing.io) < start_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                const stat = std.Io.Dir.cwd().statFile(std.testing.io, marker, .{}) catch null;
                if (stat != null) {
                    started = true;
                    break;
                }
                std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            if (!started) {
                // Slow runners can start the commit after the marker deadline. Keep
                // the cancellation contract testable and print diagnostics if the
                // operation already finished (which means the hook fixture did not
                // run).
                std.debug.print("cancel test: marker missing (running={}, pending={})\n", .{ provider.isCommitRunning(), provider.hasPendingOperations() });
                if (workbench.statusbar.main_part.model.findEntry("workbench.hint")) |hint| std.debug.print("cancel test: hint=[{s}]\n", .{hint.item.text()});
                if (std.Io.Dir.cwd().statFile(std.testing.io, hook_path, .{}) catch null) |hook_stat| std.debug.print("cancel test: hook kind={}, size={d}, permissions={d}\n", .{ hook_stat.kind, hook_stat.size, @backingInt(hook_stat.permissions) });
                if (try captureGitTest(allocator, root, &.{ "status", "--porcelain" })) |out| {
                    std.debug.print("cancel test: status=[{s}]\n", .{out});
                    allocator.free(out);
                }
                if (try captureGitTest(allocator, root, &.{ "log", "-1", "--format=%s" })) |out| {
                    std.debug.print("cancel test: log=[{s}]\n", .{out});
                    allocator.free(out);
                }
                if (try captureGitTest(allocator, root, &.{ "config", "--get", "core.hooksPath" })) |out| {
                    std.debug.print("cancel test: hooksPath=[{s}]\n", .{out});
                    allocator.free(out);
                }
                var probe_argv: std.ArrayList([]const u8) = .empty;
                defer probe_argv.deinit(allocator);
                try probe_argv.appendSlice(allocator, &.{ "git", "-C", root, "commit", "-m", "hook probe" });
                if (std.process.run(allocator, std.testing.io, .{
                    .argv = probe_argv.items,
                    .stdout_limit = .limited(4096),
                    .stderr_limit = .limited(4096),
                    .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(2000), .clock = .awake } },
                })) |probe| {
                    defer allocator.free(probe.stdout);
                    defer allocator.free(probe.stderr);
                    std.debug.print("cancel test: probe term={any} stdout=[{s}] stderr=[{s}]\n", .{ probe.term, probe.stdout, probe.stderr });
                } else |probe_err| {
                    std.debug.print("cancel test: probe error={s}\n", .{@errorName(probe_err)});
                }
                try std.testing.expect(provider.isCommitRunning());
            }
            try workbench.commands.execute("git.cancelOperation");
            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            while (provider.hasPendingOperations()) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                try std.testing.expect(time_compat.milliTimestamp(std.testing.io) < deadline);
                std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expect(!provider.isCommitRunning());
            try std.testing.expect(!keys.getContextKeyValue("operationInProgress").boolean);
            const restored_entry = workbench.statusbar.main_part.model.findEntry("status.scm.0") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(restored_entry.item.entry.command != null);

            const subject = try captureGitTest(allocator, root, &.{ "log", "-1", "--format=%s" });
            defer if (subject) |value| allocator.free(value);
            try std.testing.expect(subject != null);
            try std.testing.expectEqualStrings("initial", std.mem.trim(u8, subject.?, " \t\r\n"));
        }

        test "Workbench: git scm integration stages selected inner changes through the diff gutter" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            const original = "alpha\nabc old def stale\nunchanged1\nunchanged2\nunchanged3\nlast old\n";
            const modified = "alpha\nabc new def fresh\nunchanged1\nunchanged2\nunchanged3\nlast NEW\n";
            const partial = "alpha\nabc new def stale\nunchanged1\nunchanged2\nunchanged3\nlast old\n";
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = original });
            if (!try runGitTest(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = modified });
            const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            const settings = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
            defer allocator.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try workbench.scm.mount();
            try git_fixture.init(workbench);
            const provider = workbench.workspace_extensions.git.model.repository.?;
            const resource = provider.groups[2].resources.items[0];
            try workbench.scm.changes.?.openResource(&resource.iface);
            try pumpDiffForTests(workbench);
            const tab = workbench.activeTab().?;
            const widget = tab.diff.?.widget;
            try std.testing.expect(widget.gutter_toolbar.hasActions());
            try std.testing.expect(widget.paneWidths().toolbar > 0);
            try std.testing.expect(std.mem.endsWith(u8, widget.gutter_toolbar.original_uri, "%22ref%22%3A%22~%22%7D"));
            try workbench.setUserConfigurationValue("diffEditor.renderGutterMenu", .{ .bool = false });
            try std.testing.expectEqual(@as(usize, 0), widget.paneWidths().toolbar);
            try workbench.setUserConfigurationValue("diffEditor.renderGutterMenu", .{ .bool = true });
            try std.testing.expect(widget.paneWidths().toolbar > 0);
            const selected = @import("../../../../vs/editor/common/core/range.zig").Range.init(2, 5, 2, 8);
            try widget.modified_editor.setSelection(selected);
            try std.testing.expect(widget.gutter_toolbar.selectedMapping() != null);
            var frame: std.Io.Writer.Allocating = .init(allocator);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            const col = widget.paneWidths().toolbarLeft(widget.sideBySide());
            const row = for (0..widget.currentHeight()) |row| {
                if (try widget.pointerAt(col, row) == .pointer) break row;
            } else return error.TestExpectedDiffToolbar;
            // A diff action has its own repository even without a manual SCM
            // refresh action. Publish both groups before returning to the editor.
            provider.base.refresh_fn = null;
            try std.testing.expectEqual(@as(usize, 0), provider.groups[1].resources.items.len);
            const pane = tab.element.?.boundingRect();
            var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = pane.x.snap() + col + 1, .y = pane.y.snap() + row };
            try dispatchWindowPointer(workbench, click);
            click.kind = .up;
            try dispatchWindowPointer(workbench, click);
            try std.testing.expectEqual(@as(usize, 1), provider.groups[1].resources.items.len);
            try std.testing.expectEqual(@as(usize, 1), provider.groups[2].resources.items.len);
            try pumpDiffForTests(workbench);
            try std.testing.expectEqual(tab, workbench.activeTab().?);
            const cli = provider.git.?;
            const staged = (try cli.readRef(root, "a.txt", .index)).?;
            defer allocator.free(staged);
            try std.testing.expectEqualStrings(partial, staged);
            const working = (try cli.readRef(root, "a.txt", .working)).?;
            defer allocator.free(working);
            try std.testing.expectEqualStrings(modified, working);
            try expectLine(widget.originalModel(), 2, "abc new def stale");
            try expectLine(widget.modifiedModel(), 2, "abc new def fresh");

            // The selected toolbar disappears when the cursor collapses. Stage the
            // separate last hunk using the hunk toolbar, without staging 'fresh'.
            try widget.modified_editor.setCursorPosition(.{ .lineNumber = 6, .column = 1 });
            try std.testing.expect(widget.gutter_toolbar.selectedMapping() == null);
            const gutter = @import("../../../../vs/editor/browser/widget/diffEditor/features/gutterFeature.zig");
            const hunk = widget.state().?.mappings[widget.gutter_toolbar.currentDiff().?].line_range_mapping;
            const bounds = gutter.hunkBounds(hunk, widget.original_editor, widget.modified_editor);
            const last_row = bounds.startLineNumber - widget.modified_editor.scrollTop();
            click = .{ .kind = .down, .button = .left, .x = pane.x.snap() + widget.paneWidths().toolbarLeft(widget.sideBySide()) + 1, .y = pane.y.snap() + last_row };
            try dispatchWindowPointer(workbench, click);
            click.kind = .up;
            try dispatchWindowPointer(workbench, click);
            try pumpDiffForTests(workbench);
            const staged_hunk = (try cli.readRef(root, "a.txt", .index)).?;
            defer allocator.free(staged_hunk);
            try std.testing.expectEqualStrings("alpha\nabc new def stale\nunchanged1\nunchanged2\nunchanged3\nlast NEW\n", staged_hunk);
            try std.testing.expectEqual(@as(usize, 1), widget.changeCount());

            // The first button is upstream's registered Revert Selection; the
            // second stage action left the working model intact until this click.
            try widget.modified_editor.setSelection(@import("../../../../vs/editor/common/core/range.zig").Range.init(2, 13, 2, 18));
            try std.testing.expect(widget.gutter_toolbar.selectedMapping() != null);
            try renderFrame(workbench, &frame.writer);
            const revert_col = widget.paneWidths().toolbarLeft(widget.sideBySide());
            const revert_row = for (0..widget.currentHeight()) |r| {
                if (try widget.pointerAt(revert_col, r) == .pointer) break r;
            } else return error.TestExpectedDiffToolbar;
            click = .{ .kind = .down, .button = .left, .x = pane.x.snap() + revert_col, .y = pane.y.snap() + revert_row };
            try dispatchWindowPointer(workbench, click);
            click.kind = .up;
            try dispatchWindowPointer(workbench, click);
            try expectLine(widget.modifiedModel(), 2, "abc new def stale");
            const after_revert_disk = (try cli.readRef(root, "a.txt", .working)).?;
            defer allocator.free(after_revert_disk);
            try std.testing.expectEqualStrings(modified, after_revert_disk);

            // Undo restores the working side, then another diff is focused. The
            // typed toolbar command uses the captured pair, not the focused widget.
            try widget.modified_editor.undo();
            for (0..5000) |_| {
                if (widget.view_model.isDiffUpToDate()) break;
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(widget.view_model.isDiffUpToDate());
            try expectLine(widget.modifiedModel(), 2, "abc new def fresh");
            const other_path = try seedFile(allocator, io, &tmp, "other.txt", "unrelated");
            defer allocator.free(other_path);
            try workbench.editors.openSnapshotDiff(workbench.view_factory, io, null, other_path, "unrelated", "UNRELATED", "old", "new");
            const other = workbench.activeTab().?.diff.?.widget;
            try std.testing.expect(other != widget);
            const command_argument = @import("../../../../vs/platform/commands/common/commands.zig").CommandArgument;
            const captured = gutter.DiffEditorSelectionHunkToolbarContext{
                .mapping = widget.state().?.mappings[0].line_range_mapping,
                .originalWithModifiedChanges = "",
                .modifiedUri = widget.modifiedModel().uri(),
                .originalUri = widget.originalModel().uri(),
                .modifiedEncoding = "utf8",
            };
            try std.testing.expect(try workbench.commands.platform.executeWithArgument("diffEditor.revert", command_argument.from(gutter.DiffEditorSelectionHunkToolbarContext, &captured)));
            try expectLine(widget.modifiedModel(), 2, "abc new def stale");
            try expectLine(other.modifiedModel(), 1, "UNRELATED");
            try std.testing.expectEqual(other, workbench.activeTab().?.diff.?.widget);
        }

        test "Workbench: git unstage selected ranges preserves other staged lines and the working file" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "anchor\none\ntwo\nthree\n" });
            const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(path);
            try std.testing.expect(try runGitTest(allocator, root, &.{ "add", "a.txt" }));
            try std.testing.expect(try runGitTest(allocator, root, &.{ "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "seed" }));
            const initial_index = "anchor\nONE\nTWO\nTHREE\n";
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = initial_index });
            try std.testing.expect(try runGitTest(allocator, root, &.{ "add", "a.txt" }));
            const working = "anchor\nONE\nTWO\nworking only\n";
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = working });
            const window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);
            try workbench.workspace_extensions.git.commands.openDiff(path, .head, .index);
            try pumpDiffForTests(workbench);
            const widget = workbench.activeTab().?.diff.?.widget;
            const cli = workbench.workspace_extensions.git.model.repository.?.git.?;
            for ([_]struct { selection: Range, expected: []const u8 }{
                .{ .selection = Range.init(1, 2, 1, 2), .expected = initial_index },
                .{ .selection = Range.init(3, 2, 4, 3), .expected = "anchor\nONE\ntwo\nthree\n" },
                .{ .selection = Range.init(2, 2, 2, 2), .expected = "anchor\none\ntwo\nthree\n" },
            }) |case| {
                try widget.modified_editor.setSelection(case.selection);
                _ = try workbench.commands.execute("git.unstageSelectedRanges");
                try pumpDiffForTests(workbench);
                const index = (try cli.readRef(root, "a.txt", .index)).?;
                defer allocator.free(index);
                try std.testing.expectEqualStrings(case.expected, index);
            }
            const contents = (try cli.readRef(root, "a.txt", .working)).?;
            defer allocator.free(contents);
            try std.testing.expectEqualStrings(working, contents);
        }

        test "Git resource actions stage unstage and resolve discard confirmation against the current repository" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" }));
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "resource.txt", .data = "base\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "resource.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "resource.txt", .data = "changed\n" });
            const window = try TestWindow.init(allocator, io, &.{}, 80, 20);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);
            const provider = workbench.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            const argument = @import("../../../../vs/platform/commands/common/commands.zig").CommandArgument;
            const resource = @import("../../../../vs/workbench/contrib/scm/common/scm.zig").ISCMResource;
            try std.testing.expectEqual(@as(usize, 1), provider.groups[2].resources.items.len);
            try std.testing.expect(try workbench.commands.platform.executeWithArgument("git.stage", argument.from(resource, &provider.groups[2].resources.items[0].iface)));
            try std.testing.expectEqual(@as(usize, 1), provider.groups[1].resources.items.len);
            try std.testing.expectEqual(@as(usize, 0), provider.groups[2].resources.items.len);
            try std.testing.expect(try workbench.commands.platform.executeWithArgument("git.unstage", argument.from(resource, &provider.groups[1].resources.items[0].iface)));
            try std.testing.expectEqual(@as(usize, 1), provider.groups[2].resources.items.len);
            try std.testing.expect(try workbench.commands.platform.executeWithArgument("git.clean", argument.from(resource, &provider.groups[2].resources.items[0].iface)));
            try std.testing.expect(workbench.isDialogOpen());
            var escape: ui.KeyEvent = .{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(escape.default_prevented);
            const unchanged = try tmp.dir.readFileAlloc(io, "resource.txt", allocator, .limited(1024));
            defer allocator.free(unchanged);
            try std.testing.expectEqualStrings("changed\n", unchanged);
            try std.testing.expect(try workbench.commands.platform.executeWithArgument("git.clean", argument.from(resource, &provider.groups[2].resources.items[0].iface)));
            var left: ui.KeyEvent = .{ .key = .left };
            workbench.ui_window.document().dispatchEvent(&left);
            try std.testing.expect(left.default_prevented);
            var enter: ui.KeyEvent = .{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(enter.default_prevented);
            const restored = try tmp.dir.readFileAlloc(io, "resource.txt", allocator, .limited(1024));
            defer allocator.free(restored);
            try std.testing.expectEqualStrings("base\n", restored);
            try std.testing.expectEqual(@as(usize, 0), provider.groups[2].resources.items.len);

            // Permanent discard is file-only and notifies the same listeners as
            // a tracked restore without waiting for a native watcher round trip.
            try tmp.dir.writeFile(io, .{ .sub_path = "loose.txt", .data = "temporary" });
            try provider.runRefresh();
            const group = &provider.groups[if (provider.untrackedMode() == .separate) @as(usize, 3) else 2];
            try std.testing.expectEqual(1, group.resources.items.len);
            const file_api = @import("../../../../vs/platform/files/common/files.zig");
            const Sink = struct {
                deleted: bool = false,
                fn notify(context: *anyopaque, changes: []const file_api.IFileChange) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    for (changes) |change| {
                        if (change.type == .DELETED and std.mem.eql(u8, std.fs.path.basename(change.resource), "loose.txt")) self.deleted = true;
                    }
                }
            };
            var sink: Sink = .{};
            const listener = file_api.IFileChangeListener{ .context = &sink, .callback = Sink.notify };
            workbench.disk_resource_provider.addChangeListener(listener);
            defer workbench.disk_resource_provider.removeChangeListener(listener);
            try std.testing.expect(try workbench.commands.platform.executeWithArgument("git.clean", argument.from(resource, &group.resources.items[0].iface)));
            left = .{ .key = .left };
            workbench.ui_window.document().dispatchEvent(&left);
            enter = .{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(sink.deleted);
            try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "loose.txt", .{}));
            try std.testing.expectEqual(0, group.resources.items.len);
        }

        test "Workbench: git scm integration peek actions stage and revert only the selected change" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" }));
            _ = try runGitTest(a, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" });
            const original = "one\ntwo\nthree\nfour\nfive\nsix\n";
            const modified = "one\nTWO\nthree\nfour\nfive\nSIX\n";
            const partial = "one\nTWO\nthree\nfour\nfive\nsix\n";
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = original });
            if (!try runGitTest(a, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
            if (!try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = modified });
            const path = try std.fs.path.join(a, &.{ root, "a.txt" });
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 100, 30);
            defer window.deinit();
            const workbench = window.workbench;
            const settings = try std.fs.path.join(a, &.{ root, ".git", "test-settings.json" });
            defer a.free(settings);
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try restoreContributions(workbench);
            try git_fixture.init(workbench);
            const provider = workbench.workspace_extensions.git.model.repository.?;
            const entry = workbench.quick_diff.instance.?.entries.items[0];
            const primary = provider.quickDiffProviders()[0].id;
            const controller = entry.peek_controller.?;
            const tab = workbench.activeTab().?;
            const Harness = struct {
                fn wait(wb: *Workbench, item: *@import("../../../../vs/workbench/contrib/scm/browser/quickDiffDecorator.zig").Entry, id: []const u8, count: usize) !void {
                    for (0..5000) |_| {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (item.model.quick_diff_changes.get(id)) |indices| {
                            if (indices.items.len == count) return;
                        }
                        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                    return error.TestExpectedQuickDiffChanges;
                }
                fn button(pane: *Tab, peek: *@import("../../../../vs/workbench/contrib/scm/browser/quickDiffWidget.zig").QuickDiffWidget, id: []const u8) !void {
                    var child = peek.peek.action_bar.?.firstChild();
                    const node = while (child) |item| : (child = item.next) {
                        if (std.mem.eql(u8, item.getAttribute("data-peek-action") orelse "", id)) break item;
                    } else return error.TestExpectedPeekAction;
                    const rect = node.boundingRect();
                    const surface = pane.view.surfaceContext();
                    var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = rect.x.snap() + 1 - surface.x, .y = rect.y.snap() - surface.y };
                    _ = try pane.view.dispatchMouse(&click);
                    try std.testing.expect(click.default_prevented);
                }
            };
            try Harness.wait(workbench, entry, primary, 2);
            const retained_original = entry.model.getDiffEditorModel(primary).?.original_document;
            try expectLine(retained_original.model, 2, "two");
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            try renderFrame(workbench, &frame.writer);
            try controller.navigate(true, 2);
            try renderFrame(workbench, &frame.writer);
            try Harness.button(tab, controller.widget.?, "git.stageChange");
            try std.testing.expect(controller.widget == null);
            try std.testing.expectEqual(tab, workbench.activeTab().?);
            // The original resource event starts a targeted resolver refresh now,
            // before the repository's 1,100 ms general change deadline.
            const original_key = try @import("../../../../vs/base/common/stdUri.zig").resourceKey(a, retained_original.model.uri());
            defer a.free(original_key);
            try std.testing.expect(workbench.text_model_resolver.pending.contains(original_key));
            const index = (try provider.git.?.readRef(root, "a.txt", .index)).?;
            defer a.free(index);
            try std.testing.expectEqualStrings(partial, index);
            const unchanged = try tmp.dir.readFileAlloc(io, "a.txt", a, .limited(1024));
            defer a.free(unchanged);
            try std.testing.expectEqualStrings(modified, unchanged);
            try Harness.wait(workbench, entry, primary, 1);
            try std.testing.expectEqual(@as(usize, 2), entry.model.quick_diffs.len);
            try std.testing.expectEqual(.secondary, entry.model.quick_diffs[1].kind);
            try std.testing.expectEqual(retained_original, entry.model.getDiffEditorModel(primary).?.original_document);
            try expectLine(retained_original.model, 2, "TWO");
            try std.testing.expect(!retained_original.isDirty());
            try controller.navigate(true, 6);
            try std.testing.expectEqualStrings(primary, controller.widget.?.provider_id);
            try renderFrame(workbench, &frame.writer);
            try Harness.button(tab, controller.widget.?, "git.revertChange");
            try std.testing.expect(controller.widget == null);
            const saved = try tmp.dir.readFileAlloc(io, "a.txt", a, .limited(1024));
            defer a.free(saved);
            try std.testing.expectEqualStrings(partial, saved);
            var contents = try tab.editor.model.getValue(null, false);
            defer contents.deinit();
            try std.testing.expectEqualStrings(partial, contents.items);
            try tab.editor.undo();
            var restored = try tab.editor.model.getValue(null, false);
            defer restored.deinit();
            try std.testing.expectEqualStrings(modified, restored.items);
        }

        test "Workbench: git scm integration, shared working files and read-only revision snapshots" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];

            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" }));
            _ = try runGitTest(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "published.txt", .data = "published\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "a.txt", "published.txt" })) return error.SkipZigTest;
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" })) return error.SkipZigTest;

            // Working-tree modification (two change blocks), staged addition and
            // untracked file.
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\nTWO\nthree\nFOUR\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "staged.txt", .data = "staged\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "untracked.txt", .data = "untracked\n" });
            if (!try runGitTest(allocator, root, &.{ "add", "staged.txt" })) return error.SkipZigTest;

            const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(path);
            const staged_path = try std.fs.path.join(allocator, &.{ root, "staged.txt" });
            defer allocator.free(staged_path);
            const untracked_path = try std.fs.path.join(allocator, &.{ root, "untracked.txt" });
            defer allocator.free(untracked_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const settings_path = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
            defer allocator.free(settings_path);
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.layout.setSize(.sidebar, 28);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try restoreContributions(workbench);
            try workbench.scm.mount();
            try git_fixture.init(workbench);

            try std.testing.expect(workbench.workspace_extensions.git.model.repository != null);
            try std.testing.expect(workbench.scm.changes != null);
            try std.testing.expect(workbench.quick_diff.instance != null);
            const quick_diff = &workbench.quick_diff.instance.?;
            try std.testing.expectEqual(@as(usize, 1), quick_diff.count());
            try std.testing.expect(!quick_diff.ignore_trim_whitespace);
            try std.testing.expect(!quick_diff.config.gutter_pattern.added);
            try std.testing.expect(quick_diff.config.gutter_pattern.modified);
            try workbench.setUserConfigurationValue("scm.diffDecorationsGutterPattern.added", .{ .bool = true });
            try std.testing.expect(quick_diff.config.gutter_pattern.added);
            try workbench.setUserConfigurationValue("scm.diffDecorationsIgnoreTrimWhitespace", .{ .string = "inherit" });
            try std.testing.expect(quick_diff.entries.items[0].model.ignore_trim_whitespace);
            try workbench.setUserConfigurationValue("diffEditor.ignoreTrimWhitespace", .{ .bool = false });
            try std.testing.expect(!quick_diff.entries.items[0].model.ignore_trim_whitespace);
            try workbench.setUserConfigurationValue("scm.diffDecorationsIgnoreTrimWhitespace", .{ .string = "true" });
            try std.testing.expect(quick_diff.entries.items[0].model.ignore_trim_whitespace);
            // The change peek is a real embedded diff editor inside the file's ViewZone.
            {
                try workbench.setUserConfigurationValue("scm.diffDecorationsIgnoreTrimWhitespace", .{ .string = "false" });
                const entry = quick_diff.entries.items[0];
                var spins: usize = 0;
                while (entry.model.changes.items.len < 2 and spins < 5000) : (spins += 1) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
                }
                try std.testing.expectEqual(@as(usize, 2), entry.model.changes.items.len);
                // Upstream only offers the staged provider for paths in the index group.
                try std.testing.expectEqual(@as(usize, 1), entry.model.quick_diffs.len);
                try std.testing.expectEqual(.primary, entry.model.quick_diffs[0].kind);
                const controller = entry.peek_controller orelse return error.TestExpectedQuickDiffController;
                const tab = workbench.activeTab().?;
                var peek_frame: std.Io.Writer.Allocating = .init(allocator);
                defer peek_frame.deinit();
                try renderFrame(workbench, &peek_frame.writer);
                const start_row = tab.view.visibleRowOf(.{ .lineNumber = 2, .column = 1 }).? + tab.editor.top_inset_rows;
                var mouse: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = tab.editor.quickDiffCellColumn(), .y = start_row };
                try std.testing.expect(try tab.view.dispatchMouse(&mouse));
                mouse.kind = .up;
                mouse.default_prevented = false;
                try std.testing.expect(try tab.view.dispatchMouse(&mouse));
                const peek = controller.widget.?;
                const embedded = peek.embedded.?;
                try std.testing.expectEqual(tab.editor.document, embedded.widget.modified_editor.document);
                const baseline = entry.model.getDiffEditorModel(peek.provider_id).?;
                try std.testing.expectEqual(baseline.original_document, embedded.widget.original_editor.document);
                try std.testing.expectEqualStrings("git", (try std.Uri.parse(baseline.resource_uri)).scheme);
                var original_reference = try workbench.text_model_api.acquireModelReference(embedded.widget.original_editor.model.uri());
                defer original_reference.dispose();
                try std.testing.expectEqual(embedded.widget.original_editor.model, original_reference.object.textEditorModel);
                try std.testing.expectEqualStrings("git", embedded.widget.original_editor.model.uri().scheme);
                try std.testing.expect(!embedded.widget.sideBySide());
                try std.testing.expect(tab.editor.dirty_diff_visible);
                try renderFrame(workbench, &peek_frame.writer);
                try std.testing.expect(embedded.widget.modified_view.isMounted());
                try std.testing.expect(peek.peek.zone.zone_id != null);
                try std.testing.expect(std.mem.indexOf(u8, peek.peek.detail, "1 of 2 changes") != null);
                try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .f3, .mods = .{ .alt = true } }));
                try std.testing.expectEqual(@as(usize, 1), peek.index);
                try std.testing.expectEqual(embedded, peek.embedded.?);
                try renderFrame(workbench, &peek_frame.writer);
                try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .f3, .mods = .{ .alt = true, .shift = true } }));
                try std.testing.expectEqual(@as(usize, 0), peek.index);
                try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } }));
                try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .f2 }));
                try std.testing.expect(peek.child_focused);
                try std.testing.expectEqual(embedded.widget.modified_editor.interface(), workbench.code_editor_api.getFocusedCodeEditor().?);
                try std.testing.expectEqual(embedded.widget.modified_editor.interface(), workbench.code_editor_api.getFocusedDiffEditor().?.getModifiedControl().?.editor);
                try renderFrame(workbench, &peek_frame.writer);
                const caret = cursorCell(workbench) orelse return error.TestExpectedEmbeddedCursor;
                const inner = embedded.widget.modified_view.surfaceContext();
                try std.testing.expect(caret.row >= inner.y);
                try std.testing.expect(caret.row > tab.view.surfaceContext().y + @as(usize, @intFromFloat(@max(0, peek.peek.zone.top))));
                var escape: ui.KeyEvent = .{ .key = .escape };
                try std.testing.expect(tab.view.dispatchKey(&escape));
                try std.testing.expect(controller.widget == null);
                try std.testing.expect(!tab.editor.dirty_diff_visible);
                try renderFrame(workbench, &peek_frame.writer);

                // Only providers intersecting the current change appear in the base
                // selector. Selecting another baseline replaces only the original.
                const Quick = @import("../../../../vs/workbench/contrib/scm/common/quickDiff.zig");
                const Alternate = struct {
                    const resource = "test-quickdiff:/alternate";
                    fn original(_: *anyopaque, a: std.mem.Allocator, _: std.Uri) !?Quick.Original {
                        const uri = try a.dupe(u8, resource);
                        errdefer a.free(uri);
                        return .{ .resource_uri = uri, .ref_label = try a.dupe(u8, "Alternate") };
                    }
                };
                var alternate_reference = try workbench.text_model_resolver.createResolvedModelReference(try std.Uri.parse(Alternate.resource), "alternate.txt", "one\nalt\nthree\n", true);
                defer alternate_reference.dispose();
                var alternate: Quick.QuickDiffProvider = .{ .context = @constCast(&{}), .id = "alternate", .label = "Alternate", .get_original_fn = Alternate.original };
                const service = workbench.scm.quick_diff_service.?;
                const registration = try service.addQuickDiffProvider(&alternate);
                defer registration.dispose();
                spins = 0;
                while (entry.model.quick_diffs.len < 2 and spins < 5000) : (spins += 1) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
                }
                try std.testing.expectEqual(@as(usize, 2), entry.model.quick_diffs.len);
                try controller.navigate(true, 2);
                const multi = controller.widget.?;
                try std.testing.expect(multi.peek.picker_label.len != 0);
                const switch_action = multi.peek.picker_action.?;
                switch_action.run(switch_action.context);
                const picker = workbench.quick_access.inputService().pickerRef();
                try std.testing.expect(picker.isVisible());
                for (picker.items.items, 0..) |item, index| if (std.mem.eql(u8, item.id(), "alternate")) {
                    picker.setActiveIndex(index);
                    break;
                };
                picker.accept();
                try std.testing.expectEqualStrings("alternate", multi.provider_id);
                try std.testing.expectEqual(alternate_reference.object.textEditorModel, multi.embedded.?.widget.original_editor.model);
                try std.testing.expectEqual(tab.editor.document, multi.embedded.?.widget.modified_editor.document);
                try renderFrame(workbench, &peek_frame.writer);
                try workbench.commands.execute("closeQuickDiff");
                try std.testing.expect(controller.widget == null);
                try workbench.setUserConfigurationValue("scm.diffDecorationsIgnoreTrimWhitespace", .{ .string = "true" });
            }
            const initial_tabs = workbench.tabCount();
            const provider = workbench.workspace_extensions.git.model.repository.?;
            try std.testing.expect(provider.count() >= 3);
            try std.testing.expect(workbench.scm.changes.?.resourceCount() >= 3);

            // Direct configuration edits reach both views before the host polls files.
            const graph = workbench.scm.history.?;
            try workbench.setUserConfigurationValue("scm.graph.pageSize", .{ .integer = 1001 });
            try std.testing.expectEqual(@as(usize, 1000), graph.config.page_size);
            try workbench.setUserConfigurationValue("scm.graph.pageSize", .{ .integer = 0 });
            try std.testing.expectEqual(@as(usize, 1), graph.config.page_size);
            try workbench.setUserConfigurationValue("scm.graph.pageSize", null);
            try std.testing.expectEqual(@as(usize, 50), graph.config.page_size);
            try workbench.setUserConfigurationValue("scm.defaultViewMode", .{ .string = "tree" });
            try std.testing.expectEqual(scm_common.ViewMode.tree, workbench.scm.changes.?.viewMode());
            try std.testing.expectEqual(.tree, graph.viewMode());
            graph.setViewMode(.list);
            graph.setViewMode(.tree);
            try workbench.setUserConfigurationValue("scm.defaultViewMode", null);
            try std.testing.expectEqual(.tree, graph.viewMode());
            graph.setViewMode(.list);

            // The Changes view honors the upstream view-mode and sort commands.
            {
                const view = workbench.scm.changes.?;
                try std.testing.expectEqual(scm_common.ViewMode.list, view.viewMode());
                try std.testing.expectEqual(scm_view_mod.ViewSortKey.path, view.viewSortKey());
                _ = try workbench.commands.execute(scm_view_mod.SET_SORT_BY_NAME_ACTION_ID);
                try std.testing.expectEqual(scm_view_mod.ViewSortKey.name, view.viewSortKey());
                _ = try workbench.commands.execute(scm_view_mod.SET_SORT_BY_PATH_ACTION_ID);
                try std.testing.expectEqual(scm_view_mod.ViewSortKey.path, view.viewSortKey());
                _ = try workbench.commands.execute(scm_view_mod.SET_TREE_VIEW_MODE_ACTION_ID);
                try std.testing.expectEqual(scm_common.ViewMode.tree, view.viewMode());
                try std.testing.expect(view.resourceCount() >= 3);
                _ = try workbench.commands.execute(scm_view_mod.SET_LIST_VIEW_MODE_ACTION_ID);
                try std.testing.expectEqual(scm_common.ViewMode.list, view.viewMode());
            }

            // The SCM container stacks the Changes and Graph sections and the Graph
            // lists the repository commits.
            try std.testing.expect(workbench.scm.container != null);
            try std.testing.expect(workbench.scm.view_model != null);
            try std.testing.expect(workbench.scm.history != null);
            const visible_views = try workbench.scm.view_model.?.visibleViews(allocator);
            defer allocator.free(visible_views);
            try std.testing.expectEqual(@as(usize, 2), visible_views.len);
            try std.testing.expectEqualStrings("changes", visible_views[0].id);
            try std.testing.expectEqualStrings("graph", visible_views[1].id);

            const history_view = workbench.scm.history.?;
            history_view.scroll = 1;
            history_view.onHistoryItemRefsChanged(true);
            try std.testing.expect(history_view.isOutdated());
            // Upstream `git.refresh` drops empty ref deltas in ExtHostSCM;
            // explicit Graph refresh clears the outdated indicator and reloads.
            try workbench.commands.execute("git.refresh");
            try std.testing.expect(history_view.isOutdated());
            try workbench.commands.execute(scm_history_view_mod.REFRESH_GRAPH_ACTION_ID);
            try std.testing.expect(!history_view.isOutdated());
            try pumpHistoryForTests(workbench);
            try std.testing.expect(history_view.view_models.len > 0);
            try std.testing.expect(history_view.rows.items.len > 0);
            try std.testing.expect(history_view.hasCurrentHistoryItem() or history_view.view_models.len > 0);

            // Collapsing the Graph section keeps the header and gives the space to
            // Changes; rendering both states must not crash.
            _ = try workbench.showActivityById("scm");
            workbench.scm.view_model.?.setCollapsed("graph", true);
            try std.testing.expect(workbench.scm.view_model.?.isCollapsed("graph"));
            var scm_frame: std.Io.Writer.Allocating = .init(allocator);
            defer scm_frame.deinit();
            try renderFrame(workbench, &scm_frame.writer);
            try std.testing.expect(std.mem.indexOf(u8, scm_frame.written(), "Source Control") != null);
            try std.testing.expect(std.mem.indexOf(u8, scm_frame.written(), "Graph") != null);
            // Changes renders the staged and working groups and their file names.
            try std.testing.expect(std.mem.indexOf(u8, scm_frame.written(), "Staged Changes") != null);
            try std.testing.expect(std.mem.indexOf(u8, scm_frame.written(), "staged.txt") != null);
            try std.testing.expect(std.mem.indexOf(u8, scm_frame.written(), "untracked.txt") != null);
            // The Changes tree starts with the branch-aware message input and Commit button.
            try std.testing.expect(std.mem.indexOf(u8, scm_frame.written(), "Message (Ctrl+Enter to") != null);
            try std.testing.expect(std.mem.indexOf(u8, scm_frame.written(), "\u{2713} Commit") != null);
            try std.testing.expectEqualStrings(
                "Message ({0} to commit on \"main\")",
                workbench.scm.service_api.?.repositories()[0].input.placeholder(),
            );
            workbench.scm.view_model.?.setCollapsed("graph", false);

            // A mode-1003 idle motion over a section header must not toggle it or run
            // its title actions; only a press does.
            {
                const container = workbench.scm.container.?;
                var changes_header: ?ui.Rect = null;
                for (container.sections.items) |section| {
                    if (std.mem.eql(u8, section.id, "changes")) changes_header = section.header_rect;
                }
                const header = changes_header orelse return error.TestExpectedChangesHeader;
                var hover = ui.MouseEvent{
                    .kind = .move,
                    .x = header.x.snap() + 2,
                    .y = header.y.snap(),
                };
                try dispatchWindowPointer(workbench, hover);
                try std.testing.expect(!workbench.scm.view_model.?.isCollapsed("changes"));
                hover.kind = .click;
                hover.button = .left;
                try dispatchWindowPointer(workbench, hover);
                try std.testing.expect(workbench.scm.view_model.?.isCollapsed("changes"));
                try dispatchWindowPointer(workbench, hover);
                try std.testing.expect(!workbench.scm.view_model.?.isCollapsed("changes"));
            }

            // Dragging the separator increases Changes and leaves the Graph expanded.
            try renderFrame(workbench, &scm_frame.writer);
            const scm_container = workbench.scm.container.?;
            const sash = scm_container.sashes.items[0].rect;
            const before = scm_container.bodyRect("changes").?.h;
            var drag_sash = ui.MouseEvent{
                .kind = .down,
                .x = sash.x.snap() + 3,
                .y = sash.y.snap(),
                .button = .left,
            };
            try dispatchWindowPointer(workbench, drag_sash);
            drag_sash.kind = .move;
            drag_sash.y += 2;
            try dispatchWindowPointer(workbench, drag_sash);
            drag_sash.kind = .up;
            try dispatchWindowPointer(workbench, drag_sash);
            try renderFrame(workbench, &scm_frame.writer);
            try std.testing.expectEqual(before.add(ui.LayoutUnit.fromInt(2)), scm_container.bodyRect("changes").?.h);
            try std.testing.expect(!workbench.scm.view_model.?.isCollapsed("graph"));

            // Pointer motion over the Graph body still drives the row hover: body
            // moves are forwarded to the pane while header moves only track the
            // hovered title action.
            var hover_frame: std.Io.Writer.Allocating = .init(allocator);
            defer hover_frame.deinit();
            try renderFrame(workbench, &hover_frame.writer);
            const graph_body = workbench.scm.container.?.bodyRect("graph") orelse return error.TestExpectedGraphBody;
            const body_move = ui.MouseEvent{ .kind = .move, .x = graph_body.x.snap() + 2, .y = graph_body.y.snap() };
            try dispatchWindowPointer(workbench, body_move);
            try std.testing.expect(history_view.hoveredRow() != null);
            try std.testing.expect(history_view.hoverContent() != null);
            const hover_deadline = history_view.delayed_hover.deadline.at orelse return error.MissingHoverDeadline;
            try renderFrame(workbench, &hover_frame.writer);
            try std.testing.expect(history_view.hover.element == null);
            for (0..256) |_| {
                if (history_view.delayed_hover.deadline.at == null) break;
                _ = workbench.window_events.dispatch(hover_deadline);
            }
            try std.testing.expect(history_view.hover.element != null);

            // The history hover keeps all four rounded corners and the same content
            // inset with either kind of border.
            allocator.free(history_view.hover_content.?);
            history_view.hover_content = null;
            history_view.hover_content = try allocator.dupe(u8, "7d272ae workbench: report Explorer open failures on click\nA single click opened a preview editor and discarded the change.\nthat Enter and the async open path use, and keep focus in the editor.");
            var hovered_frame: std.Io.Writer.Allocating = .init(allocator);
            defer hovered_frame.deinit();
            const caps = ui.cell_border.parseReply("\x1bP1+bcell-border;ok;1;pen,rect,round,outside,radius\x1b\\").?;
            for ([_]bool{ false, true }) |native| {
                workbench.setCellBorderCapabilities(if (native) caps else null);
                try renderFrame(workbench, &hovered_frame.writer);
                const hover = history_view.hover.element orelse return error.TestExpectedHover;
                const bounds = hover.boundingRect();
                try std.testing.expect(bounds.w.snap() >= 12 and bounds.h.snap() >= 5);
                const cells = workbench.ui_window.grid();
                const left = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w) + workbench.layout.size(.sidebar) + 1;
                const top = ui.cell.snap(history_view.hoverRect().?.y);
                const right = left + bounds.w.snap() - 1;
                const bottom = top + bounds.h.snap() - 1;
                const joint = ui.cell_border.Joint;
                for ([_]usize{ left, right, left, right }, [_]usize{ top, top, bottom, bottom }, [_]u32{ '╭', '╮', '╰', '╯' }, [_]u8{ joint.top_left, joint.top_right, joint.bottom_left, joint.bottom_right }) |x, y, glyph, round_joint| {
                    if (native) {
                        try std.testing.expectEqual(round_joint, cells.borderSetAt(x, y).joints);
                    } else {
                        try std.testing.expectEqual(glyph, cells.cluster[cells.index(x, y)]);
                    }
                }
                try std.testing.expectEqual(@as(u32, '7'), cells.cluster[cells.index(left + 2, top + 2)]);
            }
            workbench.setCellBorderCapabilities(null);
            history_view.clearHover();
            try std.testing.expect(history_view.hover.element == null);

            // A press on Graph transfers focus from the Changes input. Right
            // expands the commit immediately, before another presentation.
            try renderFrame(workbench, &scm_frame.writer);
            const message = workbench.scm.changes.?.input_box.currentNode() orelse return error.ExpectedCommitInput;
            const input_rect = message.boundingRect();
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = input_rect.x.snap() + 1, .y = input_rect.y.snap() });
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = input_rect.x.snap() + 1, .y = input_rect.y.snap() });
            const doc = workbench.ui_window.document();
            try std.testing.expect(message.contains(doc.focusedElement()));
            const graph_rect = scm_container.bodyRect("graph").?;
            try dispatchWindowPointer(workbench, body_move);
            try std.testing.expect(history_view.delayed_hover.deadline.at != null);
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = graph_rect.x.snap() + 5, .y = graph_rect.y.snap() });
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = graph_rect.x.snap() + 5, .y = graph_rect.y.snap() });
            try std.testing.expectEqualStrings("graph", scm_container.bodyForTarget(doc.focusedElement()) orelse return error.ExpectedGraphFocus);
            try std.testing.expect(history_view.delayed_hover.deadline.at == null);
            const rows_before_expand = history_view.rows.items.len;
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .right }));
            try std.testing.expect(history_view.rows.items.len > rows_before_expand);

            // An unused Graph shortcut reaches the window without changing selection.
            const before_open = history_view.selection;
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } }));
            try std.testing.expect(workbench.quick_access.isOpen());
            try std.testing.expectEqual(before_open, history_view.selection);
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .escape }));
            try std.testing.expect(!workbench.quick_access.isOpen());

            // The branch/status entry and activity badge follow the repository. The
            // repository has no remotes, so only the checkout entry is published.
            const status_entry = workbench.statusbar.main_part.model.findEntry("status.scm.0") orelse return error.TestExpectedStatusEntry;
            try std.testing.expect(std.mem.indexOf(u8, status_entry.item.text(), "main") != null);
            try std.testing.expectEqual(@as(usize, 1), workbench.scm.activity.?.status_entries.items.len);
            try std.testing.expectEqual(@as(usize, provider.count()), workbench.scm.activity.?.count);
            // Count mode follows configuration events, and a selected repository is
            // still active while the Source Control view is not shown.
            try workbench.setUserConfigurationValue("scm.countBadge", .{ .string = "off" });
            try std.testing.expectEqual(@as(usize, 0), workbench.scm.activity.?.count);
            try std.testing.expect(workbench.activity_service.getContainerBadgeDescription("scm") == null);
            const sidebar_was_shown = workbench.geometry().sidebarShown();
            if (sidebar_was_shown) try workbench.toggleSidebar();
            try std.testing.expect(!workbench.geometry().sidebarShown());
            try workbench.setUserConfigurationValue("scm.countBadge", .{ .string = "focused" });
            try std.testing.expectEqual(@as(usize, provider.count()), workbench.scm.activity.?.count);
            if (sidebar_was_shown) try workbench.toggleSidebar();
            try workbench.setUserConfigurationValue("scm.countBadge", .{ .string = "all" });

            // Open the working-tree diff from SCM, which owns the resource path only
            // until the next refresh.
            try workbench.setUserConfigurationValue("diffEditor.useInlineViewWhenSpaceIsLimited", .{ .bool = false });
            try workbench.setUserConfigurationValue("git.openDiffOnClick", .{ .bool = false });
            try workbench.scm.changes.?.openResource(&provider.groups[2].resources.items[0].iface);
            pumpOpenForTests(workbench);
            try std.testing.expect(!workbench.activeTab().?.isDiff());
            try std.testing.expectEqualStrings(path, workbench.activeTab().?.editor.path);
            try workbench.setUserConfigurationValue("git.openDiffOnClick", .{ .bool = true });
            const working_resource = provider.groups[2].resources.items[0];
            const working_input = workbench.findOpenInput(path).?;
            try std.testing.expectEqualStrings("a.txt", working_resource.relative_path);
            // A queued status refresh can replace every resource while the
            // diff opens. Keep the address for the ownership check only.
            const resource_path_address = @intFromPtr(working_resource.absolute_path.ptr);
            try workbench.scm.changes.?.openResource(&working_resource.iface);
            try pumpDiffForTests(workbench);
            var tab = workbench.activeTab() orelse return error.TestExpectedTab;
            try std.testing.expect(tab.isDiff());
            try std.testing.expectEqual(@as(usize, 2), tab.diff.?.widget.changeCount());
            try std.testing.expect(!tab.editor.isReadOnly());
            try std.testing.expect(tab.diff.?.widget.original_editor.isReadOnly());
            try std.testing.expectEqual(working_input.document.model, tab.editor.model);
            try std.testing.expectEqualStrings("git", tab.diff.?.widget.originalModel().uri().scheme);
            try std.testing.expectEqualStrings("file", tab.editor.model.uri().scheme);
            try std.testing.expectEqualStrings(path, tab.diff.?.model.modified_path);
            try std.testing.expect(@intFromPtr(tab.diff.?.model.modified_path.ptr) != resource_path_address);

            // Dispatching the pending repository and settings notifications
            // during open must preserve the explicit side-by-side layout.
            const inline_setting = "diffEditor.useInlineViewWhenSpaceIsLimited";
            try std.testing.expectEqual(false, workbench.configuration_api.getBool(inline_setting, true));
            try std.testing.expectEqual(false, tab.diff.?.widget.currentOptions().use_inline_view_when_space_is_limited);
            // The diff tab composites both panes, the center gutter and its title.
            try std.testing.expect(tab.diff.?.widget.sideBySide());
            var diff_frame: std.Io.Writer.Allocating = .init(allocator);
            defer diff_frame.deinit();
            workbench.focusEditor();
            try renderFrame(workbench, &diff_frame.writer);
            try std.testing.expect(std.mem.indexOf(u8, diff_frame.written(), "Index") != null);
            try std.testing.expect(std.mem.indexOf(u8, diff_frame.written(), "Working Tree") != null);
            try std.testing.expect(cursorCell(workbench) != null);

            // The active diff exposes its modified control. An editor command uses
            // the focused side when the user moves focus to the original control.
            const widget = tab.diff.?.widget;
            try std.testing.expect(!widget.currentOptions().ignore_trim_whitespace);
            try std.testing.expectEqual(@as(usize, 0), quick_diff.count());
            try std.testing.expectEqual(widget.modified_editor.interface(), workbench.code_editor_api.getActiveCodeEditor().?);
            widget.setFocus(.original);
            try std.testing.expectEqual(widget.original_editor.interface(), workbench.code_editor_api.getFocusedCodeEditor().?);
            try workbench.commands.execute("editor.action.copyLinesDownAction");
            try std.testing.expect(!widget.original_editor.isDirty());
            widget.setFocus(.modified);

            // Navigation keys are TUI-specific (Alt-Up/Alt-Down).
            const before_change = tab.diff.?.widget.current_change;
            const next_key = ui.KeyEvent{ .key = .down, .mods = .{ .alt = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &next_key));
            try std.testing.expect(tab.diff.?.widget.current_change != before_change);
            const previous_key = ui.KeyEvent{ .key = .up, .mods = .{ .alt = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &previous_key));
            try std.testing.expectEqual(before_change, tab.diff.?.widget.current_change);

            // A comparison edits the same working resource and forwards dirty state;
            // the revision side remains immutable. Undo restores the file contents.
            try std.testing.expectError(error.ReadOnly, widget.original_editor.save());
            try widget.modified_editor.setCursorPosition(.{ .lineNumber = 1, .column = 1 });
            try widget.modified_editor.insertText("x");
            try std.testing.expect(tab.input.isDirty());
            try std.testing.expect(working_input.document.isDirty());
            try expectLine(working_input.document.model, 1, "xone");
            try widget.modified_editor.undo();
            try std.testing.expect(!tab.input.isDirty());
            try std.testing.expect(!working_input.document.isDirty());
            _ = try tab.input.save(0);
            try expectLine(working_input.document.model, 1, "one");

            // Staged and untracked diffs open with distinct titles/keys.
            try workbench.workspace_extensions.git.commands.openDiff(staged_path, .head, .index);
            try pumpDiffForTests(workbench);
            const staged_tab = workbench.activeTab().?;
            try std.testing.expect(staged_tab.isDiff());
            try std.testing.expect(staged_tab.editor.isReadOnly());
            try std.testing.expectEqualStrings("git", staged_tab.editor.model.uri().scheme);
            try std.testing.expect(std.mem.indexOf(u8, staged_tab.input.getName(), "HEAD") != null);
            try std.testing.expect(std.mem.indexOf(u8, staged_tab.input.getName(), "Index") != null);

            // Index <-> working tree diff for a file that was staged and then edited.
            try tmp.dir.writeFile(io, .{ .sub_path = "staged.txt", .data = "staged\nmore\n" });
            try workbench.workspace_extensions.git.commands.openDiff(staged_path, .index, .working);
            try pumpDiffForTests(workbench);
            const index_working_tab = workbench.activeTab().?;
            try std.testing.expect(index_working_tab.isDiff());
            try std.testing.expect(!index_working_tab.editor.isReadOnly());
            try std.testing.expectEqualStrings("file", index_working_tab.editor.model.uri().scheme);
            try std.testing.expect(std.mem.indexOf(u8, index_working_tab.input.getName(), "Index") != null);
            try std.testing.expect(std.mem.indexOf(u8, index_working_tab.input.getName(), "Working Tree") != null);
            // Snapshot identities use the filesystem path, not its spelling.
            const staged_alias = try std.fmt.allocPrint(allocator, "{s}/./staged.txt", .{root});
            defer allocator.free(staged_alias);
            try std.testing.expect(index_working_tab.diff.?.matches(staged_alias, "Index", "Working Tree"));

            try workbench.workspace_extensions.git.commands.openDiff(untracked_path, .empty, .working);
            try pumpDiffForTests(workbench);
            const untracked_tab = workbench.activeTab().?;
            try std.testing.expect(untracked_tab.isDiff());
            try std.testing.expectEqual(initial_tabs + 4, workbench.tabCount());

            // Reopening from the rebuilt SCM rows refreshes and activates the same tab.
            workbench.scm.refreshActiveRepository();
            const refreshed_resource = provider.groups[2].resources.items[0];
            try std.testing.expectEqualStrings("a.txt", refreshed_resource.relative_path);
            try workbench.scm.changes.?.openResource(&refreshed_resource.iface);
            try pumpDiffForTests(workbench);
            try std.testing.expectEqual(tab, workbench.activeTab().?);
            try std.testing.expectEqual(initial_tabs + 4, workbench.tabCount());

            // Git chooses index -> working for a partially staged resource, and the
            // editor service reuses its already-open snapshot pane.
            var partially_staged: ?*@import("../repository.zig").GitScmResource = null;
            for (provider.groups[2].resources.items) |resource| {
                if (std.mem.eql(u8, resource.relative_path, "staged.txt")) {
                    partially_staged = resource;
                    break;
                }
            }
            const staged_resource = partially_staged orelse return error.TestExpectedPartiallyStagedResource;
            try workbench.scm.changes.?.openResource(&staged_resource.iface);
            try pumpDiffForTests(workbench);
            try std.testing.expectEqual(index_working_tab, workbench.activeTab().?);
            try std.testing.expectEqual(initial_tabs + 4, workbench.tabCount());

            // A root commit supplies only a modified URI. As in _onDidOpen,
            // Graph opens that revision directly, even with a live working file.
            var change_row: ?usize = null;
            for (history_view.rows.items, 0..) |row, row_index| {
                if (std.meta.activeTag(row) == .change) {
                    change_row = row_index;
                    break;
                }
            }
            try std.testing.expect(change_row != null);
            history_view.selection = change_row.?;
            const added_change = history_view.rows.items[change_row.?].change.change;
            try std.testing.expect(added_change.original_uri == null);
            const added_key = try std_uri.resourceKey(allocator, try std.Uri.parse(added_change.modified_uri.?));
            defer allocator.free(added_key);
            _ = try history_view.handleKey(&.{ .key = .enter });
            try std.testing.expect(workbench.editor_opening.pending_resource_open != null);
            for (0..5000) |_| {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (workbench.editor_opening.pending_resource_open == null) break;
                try std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake);
            }
            const commit_tab = workbench.activeTab() orelse return error.TestExpectedTab;
            try std.testing.expect(commit_tab.text_resource_input != null);
            try std.testing.expect(commit_tab.editor.isReadOnly());
            const opened_key = try std_uri.resourceKey(allocator, commit_tab.editor.model.uri());
            defer allocator.free(opened_key);
            try std.testing.expectEqualStrings(added_key, opened_key);

            // Git resource inputs have no upstream text-resource serializer.
            var registry = editor_factory.EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            var file_serializer = TestWindow.createFileSerializer(workbench);
            defer file_serializer.deinit();
            try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file_serializer.interface());
            const diff_input = @import("../../../../vs/workbench/common/editor/diffEditorInput.zig");
            var diff_serializer = diff_input.DiffEditorSerializer.init(allocator, &registry);
            try registry.registerEditorSerializer(diff_input.ID, diff_serializer.interface());
            var serialized = try workbench.part.createState(allocator, &registry);
            defer serialized.deinit(allocator);
            var serialized_editors: usize = 0;
            for (serialized.groups) |group_data| serialized_editors += group_data.editors.len;
            // Only the normal file tab is serialized. Both the history resource
            // and comparisons with virtual sides lack a serializer.
            try std.testing.expectEqual(initial_tabs, serialized_editors);

            // A working file that was first resolved by a comparison can be opened
            // separately without a duplicate working copy.
            const working_model = index_working_tab.editor.model;
            try workbench.openPath(staged_path);
            const staged_file_tab = workbench.activeTab().?;
            try std.testing.expect(!staged_file_tab.isDiff());
            try std.testing.expectEqual(working_model, staged_file_tab.editor.model);
            try std.testing.expect(workbench.workingCopyService().hasResource(staged_file_tab.editor.path));
            _ = try workbench.closeActive();
            try std.testing.expect(workbench.workingCopyService().hasResource(index_working_tab.editor.path));

            // Quick-diff decorations can be disabled and detach the gutter cell.
            try workbench.openPath(path);
            const file_tab = workbench.activeTab().?;
            try std.testing.expect(!file_tab.isDiff());
            try std.testing.expect(quick_diff.contains(file_tab.editor));
            try workbench.setUserConfigurationValue("scm.diffDecorations", .{ .string = "none" });
            try std.testing.expectEqual(@as(usize, 0), file_tab.editor.lineDecorationsWidth());
            try std.testing.expectEqual(@as(usize, 0), quick_diff.count());
            try workbench.setUserConfigurationValue("scm.diffDecorations", .{ .string = "overview" });
            try std.testing.expect(quick_diff.contains(file_tab.editor));
            try std.testing.expectEqual(@as(usize, 0), file_tab.editor.lineDecorationsWidth());
            try workbench.setUserConfigurationValue("scm.diffDecorations", .{ .string = "all" });
            try std.testing.expectEqual(@as(usize, 1), file_tab.editor.lineDecorationsWidth());

            // The commit input commits the index. The `git.commit` command reads the
            // SCM input model, like upstream's command.
            {
                var input = workbench.scm.service_api.?.repositories()[0].input;
                input.setValue("scm commit message", false);
                workbench.scm.changes.?.refresh();
                try std.testing.expect(provider.repository.stateRef().index_changes.len > 0);
                // SCMActionButton now consumes the Git provider's grouped secondary
                // commands, rather than building Git-specific rows in Workbench.
                try workbench.scm.changes.?.showCommitMenu(.{ .x = 1, .y = 1 });
                const commit_rows = workbench.context_menu_service.current.?.items.items;
                try std.testing.expectEqual(@as(usize, 5), commit_rows.len);
                try std.testing.expectEqualStrings("Commit", commit_rows[0].label);
                try std.testing.expectEqualStrings("Commit (Amend)", commit_rows[1].label);
                try std.testing.expectEqual(ui.ContextMenuItemType.separator, commit_rows[2].type);
                try std.testing.expectEqualStrings("Commit & Push", commit_rows[3].label);
                try std.testing.expectEqualStrings("Commit & Sync", commit_rows[4].label);
                workbench.context_menu_service.hideContextMenu();
                _ = try workbench.commands.execute("git.commit");
                try pumpGitOperations(workbench);
                const after_commit = provider.repository.stateRef();
                try std.testing.expectEqual(@as(usize, 0), after_commit.index_changes.len);
                try std.testing.expect(after_commit.working_tree_changes.len > 0);
                try std.testing.expectEqualStrings("", input.value());
                const subject = try captureGitTest(allocator, root, &.{ "log", "-1", "--pretty=%s" });
                defer if (subject) |text| allocator.free(text);
                try std.testing.expect(subject != null);
                try std.testing.expect(std.mem.indexOf(u8, subject.?, "scm commit message") != null);

                // With an empty index the smart-commit prompt stages the changed
                // files before committing.
                input.setValue("smart commit", false);
                workbench.scm.changes.?.refresh();
                _ = try workbench.commands.execute("git.commit");
                try std.testing.expect(workbench.isDialogOpen());
                const smart_prompt = workbench.dialog_handler.current orelse return error.TestExpectedDialog;
                try std.testing.expect(std.mem.indexOf(u8, smart_prompt.message, "There are no staged changes to commit.") != null);
                var accept_smart = ui.KeyEvent{ .key = .enter };
                workbench.ui_window.document().dispatchEvent(&accept_smart);
                try std.testing.expect(accept_smart.default_prevented);
                try pumpGitOperations(workbench);
                const after_smart = provider.repository.stateRef();
                try std.testing.expectEqual(@as(usize, 0), after_smart.index_changes.len);
                try std.testing.expectEqual(@as(usize, 0), after_smart.working_tree_changes.len);
                try std.testing.expectEqual(@as(usize, 0), after_smart.untracked_changes.len);
                const smart_subject = try captureGitTest(allocator, root, &.{ "log", "-1", "--pretty=%s" });
                defer if (smart_subject) |text| allocator.free(text);
                try std.testing.expect(smart_subject != null);
                try std.testing.expect(std.mem.indexOf(u8, smart_subject.?, "smart commit") != null);
            }
        }

        test "Workbench: SCM headers toggle on click and Load More pages the history" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];

            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            var number: usize = 0;
            while (number < 4) : (number += 1) {
                const contents = try std.fmt.allocPrint(allocator, "commit {d}\n", .{number});
                defer allocator.free(contents);
                try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = contents });
                if (!try runGitTest(allocator, root, &.{ "add", "a.txt" })) return error.SkipZigTest;
                const message = try std.fmt.allocPrint(allocator, "commit {d}", .{number});
                defer allocator.free(message);
                if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", message })) return error.SkipZigTest;
            }

            const path = try std.fmt.allocPrint(allocator, "{s}/a.txt", .{root});
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            try git_fixture.init(workbench);
            _ = try workbench.showActivityById("scm");
            try workbench.layout.setSize(.sidebar, 40);

            const view = workbench.scm.history orelse return error.TestExpectedHistoryView;
            view.setConfig(.{ .page_size = 2, .page_on_scroll = false });
            try view.refresh(.reload);
            try pumpHistoryForTests(workbench);
            try std.testing.expectEqual(@as(usize, 3), view.rows.items.len);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const container = workbench.scm.container orelse return error.TestExpectedScmContainer;

            const keys = workbench.core.context_keys;
            try std.testing.expect(keys.getContextKeyValue("view.workbench.scm.visible").boolean);
            try std.testing.expect(keys.getContextKeyValue("view.workbench.scm.history.visible").boolean);
            try std.testing.expectEqual(view, workbench.views_api.getActiveViewWithId(@TypeOf(view.*)).?);
            try std.testing.expect(workbench.views_api.isViewVisible("workbench.scm.history"));
            try std.testing.expect(keys.getContextKeyValue("view.graph.visible") == .undefined_value);

            // Pointer motion over the Graph header never collapses the section and
            // never runs a title action; only a left click does. Hovering a title
            // action marks it in the ui surface's hover chain, which paints its
            // declared hover style.
            const header = container.sections.items[1].header_rect;
            const graph_header_y = header.y.snap();
            const header_start = header.x.snap();
            const header_end = header_start + header.w.snap();
            const header_element = container.headers.items[3].body.element orelse return error.TestExpectedScmContainer;
            const over_title = ui.MouseEvent{ .kind = .move, .x = header_start + 1, .y = graph_header_y };
            try dispatchWindowPointer(workbench, over_title);
            try std.testing.expect(!container.model.isCollapsed("graph"));
            for (container.headers.items[3].nodes.items) |entry| {
                if (entry.id.len != 0) try std.testing.expect(!entry.node.isHovered());
            }
            var action_x: ?usize = null;
            var scan = header_end;
            while (scan > header_start) {
                scan -= 1;
                const hit = container.hitTest(header, scan, graph_header_y) orelse continue;
                if (hit == .action and std.mem.eql(u8, hit.action.action, scm_history_view_mod.GRAPH_MENU_ACTION_ID)) {
                    action_x = scan;
                    break;
                }
            }
            try std.testing.expect(action_x != null);
            const mode_before = view.view_mode;
            const over_action = ui.MouseEvent{ .kind = .move, .x = action_x.?, .y = graph_header_y };
            try dispatchWindowPointer(workbench, over_action);
            try std.testing.expectEqual(mode_before, view.view_mode);
            try std.testing.expect(!container.model.isCollapsed("graph"));
            const hovered = header_element.ownerDocument().hoverTarget();
            try std.testing.expect(hovered != null);
            var on_action = false;
            for (container.headers.items[3].nodes.items) |entry| {
                if (entry.id.len != 0 and entry.node == hovered.?) on_action = true;
            }
            try std.testing.expect(on_action);

            const graph_press = ui.MouseEvent{ .kind = .down, .button = .left, .x = action_x.?, .y = graph_header_y };
            try dispatchWindowPointer(workbench, graph_press);
            try std.testing.expect(workbench.context_menu_service.current != null);
            const graph_menu = workbench.context_menu_service.current.?.popup.?;
            try std.testing.expect(!workbench.isQuickAccessOpen());
            try std.testing.expectEqual(graph_press.x, graph_menu.options.x.?);
            try std.testing.expectEqual(graph_press.y, graph_menu.options.y.?);
            try std.testing.expectEqualStrings("View as List", graph_menu.items[0].label);
            try std.testing.expectEqual(mode_before == .list, graph_menu.items[0].checked);
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .end }));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqual(.tree, view.viewMode());
            view.setViewMode(mode_before);

            const changes = workbench.scm.changes.?;
            changes.setViewMode(.tree);
            try workbench.commands.execute(scm_view_mod.CHANGES_MENU_ACTION_ID);
            const changes_menu = workbench.context_menu_service.current.?.popup.?;
            try std.testing.expectEqualStrings("View & Sort", changes_menu.items[0].label);
            try std.testing.expect(changes_menu.items[0].submenu[1].checked);
            try std.testing.expect(!changes_menu.items[0].submenu[3].enabled);
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .right }));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqual(.list, changes.viewMode());

            const header_context = ui.MouseEvent{ .kind = .down, .button = .right, .x = header_start + 1, .y = graph_header_y };
            try dispatchWindowPointer(workbench, header_context);
            const view_items = workbench.context_menu_service.current.?.popup.?.items;
            try std.testing.expectEqualStrings("Graph", view_items[view_items.len - 1].label);
            try std.testing.expect(view_items[view_items.len - 1].checked);
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .escape }));

            // Moving back over the title clears the action hover.
            try dispatchWindowPointer(workbench, over_title);
            for (container.headers.items[3].nodes.items) |entry| {
                if (entry.id.len != 0) try std.testing.expect(!entry.node.isHovered());
            }

            // The left click toggles the section; a second click restores it for the
            // Load More click below.
            const header_click = ui.MouseEvent{ .kind = .click, .x = header_start + 1, .y = graph_header_y, .button = .left };
            try dispatchWindowPointer(workbench, header_click);
            try std.testing.expect(container.model.isCollapsed("graph"));
            try std.testing.expect(!keys.getContextKeyValue("view.workbench.scm.history.visible").boolean);
            try renderFrame(workbench, &out.writer);
            const collapsed_y = ui.cell.snap(container.sections.items[1].header_rect.floatY());
            const expand_click = ui.MouseEvent{ .kind = .click, .x = header_start + 1, .y = collapsed_y, .button = .left };
            try dispatchWindowPointer(workbench, expand_click);
            try std.testing.expect(!container.model.isCollapsed("graph"));
            try renderFrame(workbench, &out.writer);

            const body = container.bodyRect("graph") orelse return error.TestExpectedGraphBody;
            try std.testing.expect(body.h.snap() >= 3);
            const x = body.x.snap() + 2;
            const y = body.y.snap() + 2;
            const click = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
            try dispatchWindowPointer(workbench, click);
            try std.testing.expectEqual(@as(usize, 3), view.rows.items.len);
            try pumpHistoryForTests(workbench);
            try std.testing.expectEqual(@as(usize, 4), view.rows.items.len);
        }

        test "Workbench: Graph scroll survives background status refreshes" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(allocator, root, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            var number: usize = 0;
            while (number < 20) : (number += 1) {
                const message = try std.fmt.allocPrint(allocator, "scroll commit {d}", .{number});
                defer allocator.free(message);
                if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", message })) return error.SkipZigTest;
            }

            const window = try TestWindow.init(allocator, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try git_fixture.init(wb);
            _ = try wb.showActivityById("scm");
            try wb.layout.setSize(.sidebar, 40);
            const view = wb.scm.history orelse return error.TestExpectedHistoryView;
            view.setConfig(.{ .page_size = 20, .page_on_scroll = false });
            try view.refresh(.reload);
            try pumpHistoryForTests(wb);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const body = wb.scm.container.?.bodyRect("graph") orelse return error.TestExpectedGraphBody;
            try dispatchWindowPointer(wb, .{ .kind = .wheel, .x = body.x.snap() + 5, .y = body.y.snap(), .delta_y = 3 });
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(@as(usize, 3), view.scroll);
            try std.testing.expectEqual(@as(usize, 3), view.row_host.?.scrollTop());

            // Selecting a row and moving the pointer must not change the
            // viewport either.
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = body.x.snap() + 5, .y = body.y.snap() + 1 });
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = body.x.snap() + 5, .y = body.y.snap() + 1 });
            try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = body.x.snap() + 5, .y = body.y.snap() + 1 });
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(@as(usize, 3), view.scroll);
            try std.testing.expect(view.selection_active);
            try dispatchWindowPointer(wb, .{ .kind = .move, .x = body.x.snap() + 5, .y = body.y.snap() + 2 });
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(@as(usize, 3), view.scroll);

            // A working-tree file change runs the automatic status read. Since
            // no branch/tag refs changed, ExtHostSCM drops the empty delta and
            // the Graph must neither reload nor move its viewport.
            const path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(path);
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "changed\n" });
            const repository = wb.workspace_extensions.git.model.repository.?;
            repository.onFileChange(path);
            const due = repository.status_timer.at orelse return error.TestExpectedStatusTimer;
            try pumpStatusForTests(wb, repository, due);
            try pumpHistoryForTests(wb);
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(@as(usize, 3), view.scroll);
            try std.testing.expectEqual(@as(usize, 3), view.row_host.?.scrollTop());
            try std.testing.expect(!view.isOutdated());

            // An external git commit moves HEAD's branch ref, so the automatic
            // status refresh publishes a non-empty ref delta and reloads Graph.
            if (!try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "external commit" })) return error.SkipZigTest;
            repository.onFileChange(path);
            const commit_due = repository.status_timer.at orelse return error.TestExpectedStatusTimer;
            try pumpStatusForTests(wb, repository, commit_due);
            try pumpHistoryForTests(wb);
            try renderFrame(wb, &out.writer);
            try std.testing.expect(view.view_models.len > 0);
            try std.testing.expectEqualStrings("external commit", view.view_models[0].history_item.subject);
        }

        test "Workbench: git scm integration opens Graph Open Changes as a real virtualized multi-diff pane" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" }));
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "old\nend\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "deleted\n" });
            try std.testing.expect(try runGitTest(allocator, root, &.{ "add", "a.txt", "b.txt" }));
            try std.testing.expect(try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "new\nend\n" });
            try tmp.dir.deleteFile(io, "b.txt");
            try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "added\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "binary.dat", .data = "\x00\x01\x02" });
            try std.testing.expect(try runGitTest(allocator, root, &.{ "add", "-A" }));
            try std.testing.expect(try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "four changes" }));

            const window = try TestWindow.init(allocator, io, &.{}, 120, 25);
            defer window.deinit();
            const wb = window.workbench;
            const settings_path = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
            defer allocator.free(settings_path);
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try wb.scm.mount();
            try git_fixture.init(wb);
            try wb.language_extensions.enable();
            try wb.setUserConfigurationValue("diffEditor.codeLens", .{ .bool = true });
            const graph = wb.scm.history orelse return error.TestExpectedHistoryView;
            try graph.refresh(.reload);
            try pumpHistoryForTests(wb);
            graph.config.always_show_actions = true;
            const rect: ui.Rect = ui.Rect.fromFloats(0, 0, 80, 10);
            try graph.body.mount(wb.layout.main_container.?);
            try graph.render(rect, true);
            try wb.ui_window.paintFrame();
            const graph_grid = wb.ui_window.grid();
            const action = for (graph_grid.cluster, 0..) |cp, index| {
                if (cp == scm_history_view_mod.open_changes_glyph) break index;
            } else return error.TestExpectedGraphOpenChangesAction;
            graph.body.element.?.remove();
            var event: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = action % graph_grid.cols, .y = action / graph_grid.cols };
            const cached = graph.changes.count();
            try std.testing.expect(try graph.handleMouse(&event, rect));
            try std.testing.expectEqual(cached, graph.changes.count());
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                    if (!multi.widget.getViewModel().?.isLoading()) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const tab = wb.activeTab() orelse return error.TestExpectedMultiDiffTab;
            const multi = multi_diff_editor_mod.fromTab(tab) orelse return error.TestExpectedMultiDiffTab;
            const vm = multi.widget.getViewModel().?;
            try std.testing.expect(!vm.isLoading());
            try std.testing.expectEqual(@as(usize, 4), vm.items().len);
            try std.testing.expectEqual(@as(usize, 4), multi.input.entries.len);
            try std.testing.expect(std.mem.endsWith(u8, multi.input.base.getName(), "(4 files)"));
            try std.testing.expect(!wb.quick_access.isPickOpen());
            var added = false;
            var deleted = false;
            var binary = false;
            var changed = false;
            for (vm.items()) |item| {
                if (item.isBinary()) {
                    binary = true;
                    try std.testing.expect(item.documentDiffItem.modified != null);
                } else if (item.documentDiffItem.original == null) {
                    added = true;
                    try expectLine(item.modified.model, 1, "added");
                } else if (item.documentDiffItem.modified == null) {
                    deleted = true;
                    try expectLine(item.original.model, 1, "deleted");
                } else {
                    changed = true;
                    try expectLine(item.original.model, 1, "old");
                    try expectLine(item.modified.model, 1, "new");
                    var resource_arena = std.heap.ArenaAllocator.init(allocator);
                    defer resource_arena.deinit();
                    try std.testing.expect(!std.mem.eql(u8, try std_uri.query(item.original.model.uri(), resource_arena.allocator()), try std_uri.query(item.modified.model.uri(), resource_arena.allocator())));
                }
            }
            try std.testing.expect(added and deleted and binary and changed);
            try std.testing.expect(multi.widget.activeControl() != null);
            try std.testing.expectEqual(multi.widget.activeControl().?.modified_editor.interface(), wb.code_editor_api.getActiveCodeEditor().?);
            const widget = multi.widget.activeControl().?;
            try std.testing.expect(widget.native_input_services != null);
            try std.testing.expect(widget.currentOptions().diff_code_lens);
            const Find = @import("../../../../vs/editor/contrib/find/browser/findController.zig").FindController;
            const modified_find = widget.modified_editor.getContribution(Find).?;
            const original_find = widget.original_editor.getContribution(Find).?;
            var find_key: ui.KeyEvent = .{ .key = .{ .char = 'f' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(tab.handleDiffKey(&find_key));
            try std.testing.expect(modified_find.isOpen() and !original_find.isOpen());
            var escape_key: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(tab.handleDiffKey(&escape_key));
            try wb.commands.execute("workbench.action.compareEditor.focusSecondarySide");
            try std.testing.expect(tab.handleDiffKey(&find_key));
            try std.testing.expect(original_find.isOpen() and !modified_find.isOpen());
            try std.testing.expect(tab.handleDiffKey(&escape_key));
            try wb.commands.execute("workbench.action.compareEditor.focusPrimarySide");
            const keys_service = &wb.context_keys;
            try std.testing.expectEqualStrings("multiDiffEditor", keys_service.getValue("activeEditor").string);
            const first_item = vm.activeDiffItem().?;
            const next_key: ui.KeyEvent = .{ .key = .f5, .mods = .{ .alt = true } };
            try std.testing.expect(dispatchWindowKey(wb, &next_key));
            try std.testing.expect(vm.activeDiffItem().? != first_item);
            const previous_key: ui.KeyEvent = .{ .key = .f5, .mods = .{ .alt = true, .shift = true } };
            try std.testing.expect(dispatchWindowKey(wb, &previous_key));
            try std.testing.expectEqual(first_item, vm.activeDiffItem().?);
            try wb.commands.execute("multiDiffEditor.collapseAll");
            try std.testing.expect(multi.widget.impl.allCollapsed());
            try std.testing.expect(keys_service.getValue("multiDiffEditorAllCollapsed").boolean);
            try wb.commands.execute("multiDiffEditor.expandAll");
            try std.testing.expect(!multi.widget.impl.allCollapsed());
            try std.testing.expect(!keys_service.getValue("multiDiffEditorAllCollapsed").boolean);
            try wb.commands.execute("diffEditor.setViewMode.inline");
            try std.testing.expect(multi.widget.activeControl().?.inlineMode());
            try wb.commands.execute("diffEditor.setViewMode.sideBySide");
            try std.testing.expect(multi.widget.activeControl().?.sideBySide());
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            try renderFrame(wb, &output.writer);
            const rendered = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(rendered);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "a.txt") != null);
            // Exercise the real mounted template. A single physical press
            // must reach the modified editor once, then the disclosure
            // button must toggle exactly once on each click.
            const first_binding = multi.widget.impl.bindingFor(first_item).?;
            const body = first_binding.template.body.element.?.boundingRect();
            const inner = first_binding.editor.?;
            {
                const Probe = struct {
                    presses: usize = 0,
                    fn observe(e: @import("../../../../vs/editor/browser/editorBrowser.zig").EditorMouseEvent, self: *@This()) !void {
                        if (e.event.kind == .down and e.event.is_trusted and e.event.current_target != null) self.presses += 1;
                    }
                };
                var probe = Probe{};
                var listener = try inner.modified_editor.on_did_mouse_event.listenDisposable(&probe, Probe.observe);
                defer listener.dispose();
                const x = body.x.snap() + inner.paneWidths().modifiedLeft() + inner.modified_editor.gutterWidth();
                const y = body.y.snap();
                try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
                try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = x, .y = y });
                try std.testing.expectEqual(@as(usize, 1), probe.presses);
            }
            for ([_]bool{ true, false }) |collapsed| {
                try renderFrame(wb, &output.writer);
                const disclosure = multi.widget.impl.bindingFor(first_item).?.template.collapse_button.boundingRect();
                try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = disclosure.x.snap(), .y = disclosure.y.snap() });
                try dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = disclosure.x.snap(), .y = disclosure.y.snap() });
                try std.testing.expectEqual(collapsed, first_item.collapsed());
            }
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expect(try graph.handleMouse(&event, rect));
            try std.testing.expectEqual(tab, wb.activeTab().?);
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
        }

        test "Workbench: git scm integration opens live Changes group and retains surviving multi-diff documents" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(allocator, root, &.{ "config", "core.autocrlf", "false" }));
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a old\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b old\n" });
            try std.testing.expect(try runGitTest(allocator, root, &.{ "add", "a.txt", "b.txt" }));
            try std.testing.expect(try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a new\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b new\n" });
            const window = try TestWindow.init(allocator, io, &.{}, 120, 25);
            defer window.deinit();
            const wb = window.workbench;
            const settings_path = try std.fs.path.join(allocator, &.{ root, ".git", "test-settings.json" });
            defer allocator.free(settings_path);
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try wb.scm.mount();
            try git_fixture.init(wb);
            const changes = wb.scm.changes orelse return error.TestExpectedChangesView;
            changes.config.always_show_actions = true;
            const rect: ui.Rect = ui.Rect.fromFloats(0, 0, 60, 20);
            // The fixed-size SCM fixture is independent of the selected sidebar.
            // Detach it before displaying the live workbench, as CompositePart does.
            const main = wb.layout.main_container.?;
            const fixture = try main.appendChild(try main.ownerDocument().createElement(.div));
            try fixture.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = 60 },
                .height = .{ .cells = 20 },
            });
            try changes.mountInput(fixture);
            try changes.render(rect, true, .{});
            try wb.ui_window.paintFrame();
            const changes_grid = wb.ui_window.grid();
            const changes_cols = changes_grid.cols;
            fixture.remove();
            const glyph = @import("../../../../vs/workbench/contrib/scm/browser/scmViewPane.zig").SCMViewPane.open_group_changes_glyph;
            var action: ?usize = null;
            var b_click: ?usize = null;
            var a_click: ?usize = null;
            for (0..@min(20, changes_grid.rows)) |row| {
                for (0..@min(60, changes_cols)) |col| {
                    const index = changes_grid.index(col, row);
                    if (action == null and changes_grid.cluster[index] == glyph) action = index;
                    if (col + 5 < @min(60, changes_cols)) {
                        if (b_click == null and changes_grid.cluster[index] == 'b' and changes_grid.cluster[index + 1] == '.' and changes_grid.cluster[index + 2] == 't' and changes_grid.cluster[index + 3] == 'x' and changes_grid.cluster[index + 4] == 't') b_click = index;
                        if (a_click == null and changes_grid.cluster[index] == 'a' and changes_grid.cluster[index + 1] == '.' and changes_grid.cluster[index + 2] == 't' and changes_grid.cluster[index + 3] == 'x' and changes_grid.cluster[index + 4] == 't') a_click = index;
                    }
                }
            }
            const action_index = action orelse return error.TestExpectedScmGroupAction;
            const b_index = b_click orelse return error.TestExpectedScmResource;
            const a_index = a_click orelse return error.TestExpectedScmResource;
            wb.setFocus(.sidebar);
            // The group toolbar observes the registered command precondition even
            // after the row has been rendered. A disabled click must not open a tab.
            const busy = try wb.context_keys.interface().createKey("operationInProgress", .{ .boolean = false });
            defer busy.dispose();
            busy.set(.{ .boolean = true });
            const before_group_click = wb.activeTab();
            var mouse: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = action_index % changes_cols, .y = action_index / changes_cols };
            try std.testing.expect(try changes.handleMouse(&mouse, rect));
            try std.testing.expectEqual(before_group_click, wb.activeTab());
            busy.set(.{ .boolean = false });
            mouse = .{ .kind = .down, .button = .middle, .x = b_index % changes_cols, .y = b_index / changes_cols };
            try std.testing.expect(try changes.handleMouse(&mouse, rect));
            try std.testing.expect(multi_diff_editor_mod.fromTab(wb.activeTab().?).?.input.isResolvingDocuments());
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                    if (!multi.widget.getViewModel().?.isLoading() and multi.input.entries.len == 2) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const tab = wb.activeTab() orelse return error.TestExpectedMultiDiffTab;
            const multi = multi_diff_editor_mod.fromTab(tab) orelse return error.TestExpectedMultiDiffTab;
            try std.testing.expect(multi.input.source_binding != null);
            try std.testing.expect(std.mem.startsWith(u8, multi.input.source_uri, "scm-multi-diff-source:"));
            try std.testing.expectEqual(@as(usize, 2), multi.input.entries.len);
            try std.testing.expect(!multi.input.isResolvingDocuments());
            const initial_vm = multi.widget.getViewModel().?;
            try std.testing.expectEqual(initial_vm.items()[1], initial_vm.activeDiffItem().?);
            try std.testing.expectEqual(.sidebar, wb.focus);
            // Reopening an existing source still reveals the explicitly clicked item.
            mouse = .{ .kind = .down, .button = .middle, .x = a_index % changes_cols, .y = a_index / changes_cols };
            try std.testing.expect(try changes.handleMouse(&mouse, rect));
            try std.testing.expectEqual(tab, wb.activeTab().?);
            try std.testing.expectEqual(initial_vm.items()[0], initial_vm.activeDiffItem().?);
            try std.testing.expectEqual(.sidebar, wb.focus);
            const target_item = initial_vm.items()[0];
            const binding = multi.widget.impl.bindingFor(target_item) orelse return error.TestExpectedMultiDiffControl;
            const original_editor = binding.editor.?.original_editor;
            const selection = @import("../../../../vs/editor/common/core/selection.zig").Selection.init(1, 1, 1, 1);
            try original_editor.setSelections(&.{selection});
            const highlight = @import("../../../../vs/editor/common/core/range.zig").Range.init(1, 2, 1, 5);
            try multi.widget.reveal(.{ .original = target_item.documentDiffItem.original.?.uri, .modified = target_item.documentDiffItem.modified.?.uri }, highlight);
            const selected = try original_editor.getSelections();
            defer allocator.free(selected);
            try std.testing.expectEqualSlices(@TypeOf(selection), &.{selection}, selected);
            const owner = @intFromPtr(binding);
            {
                const decorations = try original_editor.model.getAllDecorations(owner, false);
                defer original_editor.model.getAllocator().free(decorations);
                const found = for (decorations) |decoration| {
                    if (std.mem.eql(u8, decoration.options.description, "symbol-navigate-action-highlight")) break decoration;
                } else return error.TestExpectedSymbolHighlight;
                try std.testing.expectEqual(highlight, found.range);
                try std.testing.expectEqualStrings("symbolHighlight", found.options.className.?);
            }
            const deadline = binding.highlight_timeout.at.?;
            for (0..1000) |_| {
                if (binding.highlight_timeout.at == null) break;
                _ = wb.window_events.dispatch(deadline);
            }
            try std.testing.expect(binding.highlight_timeout.at == null);
            const after_highlight = try original_editor.model.getAllDecorations(owner, false);
            defer allocator.free(after_highlight);
            for (after_highlight) |decoration| try std.testing.expect(!std.mem.eql(u8, decoration.options.description, "symbol-navigate-action-highlight"));
            // The actual registered per-file menu sees source and item context,
            // resolves a contribution made after binding, and forwards the URI.
            const source_context = multi.widget.impl.getContextKey("scmResourceGroup").?;
            try std.testing.expect(source_context == .string);
            const title_context = wb.activePane().?.title_control.menu.?.context;
            try std.testing.expectEqualStrings(source_context.string, title_context.getValue("scmResourceGroup").string);
            const actions_mod = @import("../../../../vs/platform/actions/common/actions.zig");
            const ContextExpr = @import("../../../../vs/platform/contextkey/common/contextkey.zig").Expr;
            const Probe = struct {
                runs: usize = 0,
                correct_resource: bool = false,
                fn run(_: *anyopaque) !void {
                    return error.MissingURIArgument;
                }
                fn runArg(context: *anyopaque, argument: CommandArgument) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const resource = argument.as(std.Uri) orelse return error.MissingURIArgument;
                    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                    defer arena.deinit();
                    self.correct_resource = std.mem.eql(u8, std.fs.path.basename(try std_uri.path(resource.*, arena.allocator())), "a.txt");
                    self.runs += 1;
                }
            };
            var probe: Probe = .{};
            try wb.commands.platform.register(.{ .id = "test.multiDiffFileAction", .context = &probe, .run = Probe.run, .run_with_argument = Probe.runArg });
            defer wb.commands.platform.unregister("test.multiDiffFileAction");
            const source_group_id = try allocator.dupe(u8, source_context.string);
            defer allocator.free(source_group_id);
            const source_when: ContextExpr = .{ .Equals = .{ .key = "scmResourceGroup", .value = .{ .string = source_group_id } } };
            const item_when: ContextExpr = .{ .Defined = "test.itemScope" };
            const when: ContextExpr = .{ .And = @constCast(&[_]*const ContextExpr{ &source_when, &item_when }) };
            const registration = try wb.commands.menus.appendMenuItemTracked(actions_mod.menu_ids.MultiDiffEditorFileToolbar, .{ .command = .{ .id = "test.multiDiffFileAction", .title = "Scoped File Action", .icon = "check" }, .group = "navigation", .order = 50, .when = &when });
            defer registration.dispose();
            try target_item.documentDiffItem.setContextKeys(&.{.{ .key = "test.itemScope", .value = .{ .boolean = true } }});
            const toolbar = binding.toolbar_menu orelse return error.TestExpectedMultiDiffToolbar;
            try std.testing.expectEqualStrings(source_context.string, toolbar.context.getValue("scmResourceGroup").string);
            try std.testing.expect(toolbar.context.getValue("test.itemScope").boolean);
            var rendered_frame: std.Io.Writer.Allocating = .init(allocator);
            defer rendered_frame.deinit();
            try multi.widget.setRenderSideBySide(false);
            try renderFrame(wb, &rendered_frame.writer);
            wb.focusEditor();
            try renderFrame(wb, &rendered_frame.writer);
            const start_cell = Host.cursorCell(wb) orelse return error.TestExpectedMultiDiffCursor;
            try std.testing.expectEqual(wb.ui_window.document().focusedElement().?, wb.ui_window.document().text_cursor.?.owner);
            try std.testing.expectEqual(@as(u32, 'a'), wb.ui_window.grid().cluster[wb.ui_window.grid().index(start_cell.col, start_cell.row)]);
            try std.testing.expectEqual(@as(u32, '1'), wb.ui_window.grid().cluster[wb.ui_window.grid().index(start_cell.col - 2, start_cell.row)]);
            const added_sign = wb.ui_window.grid().index(start_cell.col - 1, start_cell.row);
            const sign = wb.ui_window.grid().cluster[added_sign];
            try std.testing.expect(sign == '+' or sign == 0xea60);
            try std.testing.expect(wb.ui_window.grid().bg[added_sign] != wb.ui_window.grid().fg[added_sign]);
            var arrow: ui.KeyEvent = .{ .key = .right };
            try std.testing.expect(dispatchWindowKey(wb, &arrow));
            try renderFrame(wb, &rendered_frame.writer);
            try std.testing.expectEqual(start_cell.col + 1, (Host.cursorCell(wb) orelse return error.TestLostMultiDiffCursor).col);
            try std.testing.expectEqual(@as(usize, 1), binding.headerRange().length());
            const header_text = try wb.ui_window.grid().rowText(allocator, binding.template.primary_path.boundingRect().y.snap());
            defer allocator.free(header_text);
            try std.testing.expect(std.mem.indexOf(u8, header_text, "a.txt") != null);
            try std.testing.expect(std.mem.indexOf(u8, header_text, root) == null);
            const open_file = for (binding.toolbar_buttons) |entry| {
                if (std.mem.eql(u8, entry.node.getAttribute("aria-label") orelse "", "Open File")) break entry.node;
            } else return error.TestExpectedOpenFileAction;
            const open_rect = open_file.boundingRect();
            const open_x = open_rect.x.snap() + 1;
            const open_y = open_rect.y.snap();
            const icon = wb.ui_window.grid().index(open_x, open_y);
            try std.testing.expectEqualStrings("Stage Changes", binding.toolbar_buttons[0].node.getAttribute("aria-label").?);
            try std.testing.expectEqual(open_file, binding.toolbar_buttons[1].node);
            const open_glyph = wb.ui_window.grid().cluster[icon];
            try std.testing.expect(open_glyph == '↗' or open_glyph == 0xea94);
            const idle = wb.ui_window.grid().bg[icon];
            for ([_]usize{ open_x, open_rect.x.snap() - 1 }) |x| {
                try dispatchWindowPointer(wb, .{ .kind = .move, .x = x, .y = open_y });
                try renderFrame(wb, &rendered_frame.writer);
                if (x == open_x) {
                    try std.testing.expect(wb.ui_window.grid().bg[icon] != idle);
                    try std.testing.expectEqual(idle, wb.ui_window.grid().bg[wb.ui_window.grid().index(open_rect.x.snap() - 1, open_y)]);
                } else {
                    try std.testing.expectEqual(idle, wb.ui_window.grid().bg[icon]);
                }
            }
            var button = binding.template.actions.firstChild();
            const node = while (button) |child| : (button = child.next) {
                if (std.mem.eql(u8, child.getAttribute("aria-label") orelse "", "Scoped File Action")) break child;
            } else return error.TestExpectedScopedFileAction;
            const button_rect = node.boundingRect();
            mouse = .{ .kind = .down, .button = .left, .x = button_rect.x.snap() - multi.widget.impl.origin_x + 1, .y = button_rect.y.snap() - multi.widget.impl.origin_y };
            try std.testing.expect(try multi.widget.dispatchMouse(&mouse));
            try std.testing.expectEqual(@as(usize, 1), probe.runs);
            try std.testing.expect(probe.correct_resource);
            try std.testing.expectEqual(node, binding.template.root.ownerDocument().focusedElement().?);
            // The retained header DOM routes keyboard activation to the same typed
            // menu action rather than forwarding the keystroke to the code editor.
            var header_key: ui.KeyEvent = .{ .key = .enter };
            try std.testing.expect(try multi.widget.dispatchKey(&header_key));
            try std.testing.expectEqual(@as(usize, 2), probe.runs);
            header_key = .{ .key = .{ .char = ' ' } };
            try std.testing.expect(try multi.widget.dispatchKey(&header_key));
            try std.testing.expectEqual(@as(usize, 3), probe.runs);
            try std.testing.expect(probe.correct_resource);
            const first_enabled = for (binding.toolbar_buttons) |button_info| {
                if (button_info.enabled) break button_info.node;
            } else return error.TestExpectedEnabledToolbarAction;
            const last_enabled = for (0..binding.toolbar_buttons.len) |offset| {
                const button_info = binding.toolbar_buttons[binding.toolbar_buttons.len - 1 - offset];
                if (button_info.enabled) break button_info.node;
            } else return error.TestExpectedEnabledToolbarAction;
            header_key = .{ .key = .home };
            try std.testing.expect(try multi.widget.dispatchKey(&header_key));
            try std.testing.expectEqual(first_enabled, binding.template.root.ownerDocument().focusedElement().?);
            header_key = .{ .key = .end };
            try std.testing.expect(try multi.widget.dispatchKey(&header_key));
            try std.testing.expectEqual(last_enabled, binding.template.root.ownerDocument().focusedElement().?);
            // Tab Focus is the actual registered editor action and window context,
            // not a special multi-diff keyboard shortcut. Traverse the real header
            // and inner editor focus stops without changing either document.
            wb.focusEditor();
            _ = binding.focusHeader(true);
            try wb.commands.execute("editor.action.toggleTabFocusMode");
            try std.testing.expect(wb.tab_focus.getTabFocusMode());
            const tab_keys = &wb.context_keys;
            try std.testing.expect(tab_keys.getValue("editorTabMovesFocus").boolean);
            const version = binding.editor.?.modified_editor.model.getVersionId();
            var focus_key: ui.KeyEvent = .{ .key = .tab };
            try std.testing.expect(dispatchWindowKey(wb, &focus_key));
            try std.testing.expect(!binding.hasHeaderFocus());
            const two_panes = binding.editor.?.sideBySide();
            if (two_panes) {
                try std.testing.expectEqual(.original, binding.editor.?.focused);
                focus_key = .{ .key = .tab };
                try std.testing.expect(dispatchWindowKey(wb, &focus_key));
                try std.testing.expectEqual(.modified, binding.editor.?.focused);
                focus_key = .{ .key = .backtab };
                try std.testing.expect(dispatchWindowKey(wb, &focus_key));
                try std.testing.expectEqual(.original, binding.editor.?.focused);
            }
            focus_key = .{ .key = .backtab };
            try std.testing.expect(dispatchWindowKey(wb, &focus_key));
            try std.testing.expect(binding.hasHeaderFocus());
            focus_key = .{ .key = .tab };
            try std.testing.expect(dispatchWindowKey(wb, &focus_key));
            if (two_panes) {
                focus_key = .{ .key = .tab };
                try std.testing.expect(dispatchWindowKey(wb, &focus_key));
            }
            focus_key = .{ .key = .tab };
            try std.testing.expect(dispatchWindowKey(wb, &focus_key));
            try std.testing.expectEqual(initial_vm.items()[1], initial_vm.activeDiffItem().?);
            const other_binding = multi.widget.impl.bindingFor(initial_vm.items()[1]) orelse return error.TestExpectedMultiDiffControl;
            try std.testing.expect(other_binding.hasHeaderFocus());
            try std.testing.expectEqual(version, target_item.modified.model.getVersionId());
            try wb.commands.execute("editor.action.toggleTabFocusMode");
            try std.testing.expect(!tab_keys.getValue("editorTabMovesFocus").boolean);
            focus_key = .{ .key = .tab };
            try std.testing.expect(dispatchWindowKey(wb, &focus_key));
            try std.testing.expectEqual(version, target_item.modified.model.getVersionId());
            try target_item.documentDiffItem.setContextKeys(&.{});
            var child = binding.template.actions.firstChild();
            while (child) |value| : (child = value.next) try std.testing.expect(!std.mem.eql(u8, value.getAttribute("aria-label") orelse "", "Scoped File Action"));
            // The normal group action follows the same input matching path.
            mouse = .{ .kind = .down, .button = .left, .x = action_index % changes_cols, .y = action_index / changes_cols };
            try std.testing.expect(try changes.handleMouse(&mouse, rect));
            try std.testing.expectEqual(tab, wb.activeTab().?);
            const a_path = try std.fs.path.join(allocator, &.{ root, "a.txt" });
            defer allocator.free(a_path);
            const b_path = try std.fs.path.join(allocator, &.{ root, "b.txt" });
            defer allocator.free(b_path);
            try std.testing.expect(wb.workingCopyService().hasResource(a_path));
            try std.testing.expect(wb.workingCopyService().hasResource(b_path));
            const surviving = multi.input.entries[1].item;
            const b_document = surviving.modified.?.textModel.?;
            try std.testing.expectEqualStrings("b.txt", std.fs.path.basename(b_document.path));
            try expectLine(b_document.model, 1, "b new");
            try expectLine(surviving.original.?.textModel.?.model, 1, "b old");
            try renderFrame(wb, &rendered_frame.writer);
            const stage_rect = binding.toolbar_buttons[0].node.boundingRect();
            // Deliver a native sample to the mounted pane. Its forwarded toolbar
            // event must reach the button without re-entering the editor container.
            try dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = stage_rect.x.snap() + 1, .y = stage_rect.y.snap() });
            for (0..6000) |_| {
                if (multi.input.entries.len == 1 and !multi.widget.getViewModel().?.isLoading()) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expectEqual(tab, wb.activeTab().?);
            try std.testing.expectEqual(@as(usize, 1), multi.input.entries.len);
            try std.testing.expectEqual(surviving, multi.input.entries[0].item);
            try std.testing.expectEqual(b_document, multi.input.entries[0].item.modified.?.textModel.?);
            try std.testing.expect(!wb.workingCopyService().hasResource(a_path));
            try std.testing.expect(wb.workingCopyService().hasResource(b_path));
            try wb.commands.execute("git.viewStagedChanges");
            for (0..6000) |_| {
                if (wb.activeTab()) |active| if (active != tab and multi_diff_editor_mod.fromTab(active) != null) {
                    if (!multi_diff_editor_mod.fromTab(active).?.widget.getViewModel().?.isLoading()) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const staged = multi_diff_editor_mod.fromTab((wb.activeTab() orelse return error.TestExpectedMultiDiffTab)) orelse return error.TestExpectedMultiDiffTab;
            try std.testing.expect(staged != multi);
            try std.testing.expectEqual(@as(usize, 1), staged.input.entries.len);
            try expectLine(staged.input.entries[0].item.original.?.textModel.?.model, 1, "a old");
            try expectLine(staged.input.entries[0].item.modified.?.textModel.?.model, 1, "a new");
            try std.testing.expect(staged.input.entries[0].item.options.read_only);
            try renderFrame(wb, &rendered_frame.writer);
            const staged_binding = staged.widget.impl.bindingFor(staged.widget.getViewModel().?.items()[0]).?;
            try std.testing.expectEqual(@as(usize, 2), staged_binding.toolbar_buttons.len);
            const unstage = staged_binding.toolbar_buttons[0].node;
            try std.testing.expectEqualStrings("Unstage Changes", unstage.getAttribute("aria-label").?);
            const unstage_rect = unstage.boundingRect();
            mouse = .{ .kind = .down, .button = .left, .x = unstage_rect.x.snap() - staged.widget.impl.origin_x + 1, .y = unstage_rect.y.snap() - staged.widget.impl.origin_y };
            try std.testing.expect(try staged.widget.dispatchMouse(&mouse));
            for (0..6000) |_| {
                if (staged.input.entries.len == 0 and multi.input.entries.len == 2) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expectEqual(@as(usize, 0), staged.input.entries.len);
            try std.testing.expectEqual(@as(usize, 2), multi.input.entries.len);
        }

        test "Workbench: git scm integration shares canonical virtual diff models across editor inputs" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "shared.txt", .data = "work\n" });
            const path = try tmp.dir.realPathFileAlloc(io, "shared.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 110, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old\n", "A\n", "Shared Original", "Modified A");
            const first = wb.activeTab().?.diff.?;
            const original = first.original_input.resolve();
            const model = original.model;
            var count: usize = 0;
            _ = try original.on_will_dispose.listen(&count, struct {
                fn disposed(_: void, value: *usize) !void {
                    value.* += 1;
                }
            }.disposed);
            var reference = try wb.text_model_api.acquireModelReference(model.uri());
            defer reference.dispose();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old\n", "B\n", "Shared Original", "Modified B");
            const second = wb.activeTab().?.diff.?;
            try std.testing.expect(first != second);
            try std.testing.expectEqual(original, second.original_input.resolve());
            try std.testing.expectEqual(model, reference.object.textEditorModel);
            try std.testing.expect(first.modified_input.resolve() != second.modified_input.resolve());
            const working = wb.editors.findResolvedFileInput(io, path).?.document;
            try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:shared-virtual"), .resources = &.{.{ .original = model.uri(), .modified = working.model.uri() }} });
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                    if (!multi.widget.getViewModel().?.isLoading()) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const multi = multi_diff_editor_mod.fromTab(wb.activeTab().?).?;
            const vm = multi.widget.getViewModel().?;
            try std.testing.expectEqual(@as(usize, 1), vm.items().len);
            try std.testing.expectEqual(original, vm.items()[0].original);
            try std.testing.expectEqual(working, vm.items()[0].modified);
            _ = try wb.closeActive();
            try std.testing.expectEqual(second, wb.activeTab().?.diff.?);
            _ = try wb.closeActive();
            try std.testing.expectEqual(first, wb.activeTab().?.diff.?);
            _ = try wb.closeActive();
            try std.testing.expect(wb.activeTab().?.diff == null);
            for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            try std.testing.expectEqual(@as(usize, 0), count);
            try expectLine(model, 1, "old");
            reference.dispose();
            for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            try std.testing.expectEqual(@as(usize, 1), count);
        }

        test "Workbench: git scm integration resolves a Git revision and an outside working file independently" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var repo = std.testing.tmpDir(.{});
            defer repo.cleanup();
            var outside = std.testing.tmpDir(.{});
            defer outside.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try repo.dir.realPath(io, &root_buffer);
            const root = root_buffer[0..root_len];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" });
            _ = try runGitTest(a, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" });
            try repo.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "revision\n" });
            const tracked = try repo.dir.realPathFileAlloc(io, "tracked.txt", a);
            defer a.free(tracked);
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "tracked.txt" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" }));
            const outside_path = try seedFile(a, io, &outside, "outside.txt", "outside\n");
            defer a.free(outside_path);
            const window = try TestWindow.init(a, io, &.{}, 110, 24);
            defer window.deinit();
            const wb = window.workbench;
            const settings_path = try std.fs.path.join(a, &.{ root, ".git", "settings.json" });
            defer a.free(settings_path);
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try git_fixture.init(wb);
            try wb.openPath(outside_path);
            const working = wb.activeTab().?.editor.document;
            try wb.activeTab().?.editor.insertText("unsaved ");
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const git_uri = try @import("../uri.zig").toGitUri(arena.allocator(), tracked, "HEAD");
            try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:mixed-git-file"), .resources = &.{.{ .original = git_uri, .modified = working.model.uri() }} });
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                    if (!multi.widget.getViewModel().?.isLoading()) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const multi = multi_diff_editor_mod.fromTab(wb.activeTab().?).?;
            const vm = multi.widget.getViewModel().?;
            try std.testing.expectEqual(@as(usize, 1), vm.items().len);
            try expectLine(vm.items()[0].original.model, 1, "revision");
            try std.testing.expectEqual(working, vm.items()[0].modified);
            try expectLine(vm.items()[0].modified.model, 1, "unsaved outside");

            // A Git file-system provider change is independent of the explicit
            // multi-diff source. Its debounce and focus barrier both precede any
            // model mutation, and the existing model receives the new contents.
            const original = vm.items()[0].original;
            try wb.host_service.setFocus(false);
            try repo.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "new revision\n" });
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "tracked.txt" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "second" }));
            wb.scm.refreshActiveRepository();
            const deadline = wb.workspace_extensions.git.provider.change_deadline.at orelse return error.MissingProviderDeadline;
            try expectLine(original.model, 1, "revision");
            for (0..1000) |_| {
                if (wb.workspace_extensions.git.provider.change_deadline.at == null) break;
                _ = wb.window_events.dispatch(deadline);
            }
            try std.testing.expect(wb.workspace_extensions.git.provider.waiting_for_focus);
            try expectLine(original.model, 1, "revision");
            try wb.host_service.setFocus(true);
            for (0..6000) |_| {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                const line1 = try original.model.getLineContent(1);
                defer line1.deinit();
                if (std.mem.eql(u8, "new revision", line1.items)) break;
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expectEqual(original, vm.items()[0].original);
            try expectLine(original.model, 1, "new revision");
            try std.testing.expect(!original.isDirty());
            try expectLine(working.model, 1, "unsaved outside");
        }

        test "Workbench: git scm integration URI models distinguish missing and binary resources and decode original buffers" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" }));
            _ = try runGitTest(a, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "encoded.txt", .data = "\xff\xfeA\x00\n\x00B\x00" });
            // Alternating NULs look like UTF-16 to the text file service.
            const binary = "ab\x00";
            try tmp.dir.writeFile(io, .{ .sub_path = "binary.dat", .data = binary });
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "encoded.txt", "binary.dat" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" }));
            // A gitlink needs no external checkout or network. The staged provider
            // reads the parent repository's textual patch for its .diff resource.
            try std.testing.expect(try runGitTest(a, root, &.{ "update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,module" }));
            const settings = try std.fs.path.join(a, &.{ root, ".git", "test-settings.json" });
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try git_fixture.init(wb);

            const resolver = @import("../../../../vs/editor/common/services/resolverService.zig");
            const git_uri = @import("../uri.zig");
            const model_resolver = @import("../../../../vs/workbench/services/textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
            const Harness = struct {
                result: ?resolver.ModelReferenceResult = null,

                fn complete(context: *anyopaque, result: resolver.ModelReferenceResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.result = result;
                }

                fn resolve(workbench: *Workbench, resource: std.Uri) !resolver.ModelReferenceResult {
                    var self: @This() = .{};
                    const request = try workbench.text_model_api.createModelReference(resource, .{ .context = &self, .complete = complete });
                    defer request.cancel();
                    for (0..5000) |_| {
                        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (self.result) |value| return value;
                        std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                    return error.TestExpectedResourceResolution;
                }
            };
            var uri_arena = std.heap.ArenaAllocator.init(a);
            defer uri_arena.deinit();
            const scratch = uri_arena.allocator();
            for ([_][]const u8{ "encoded.txt", "binary.dat", "missing.txt", "module" }, 0..) |name, index| {
                const path = try std.fs.path.join(scratch, &.{ root, name });
                const uri = if (index == 3)
                    try git_uri.toGitUriWithOptions(scratch, path, "index", .{ .submodule_of = root })
                else
                    try git_uri.toGitUri(scratch, path, "HEAD");
                try std.testing.expect(wb.file_service_api.hasProvider(uri));
                const encoded = try @import("../../../../vs/base/common/stdUri.zig").encodedResource(scratch, uri);
                try std.testing.expectError(error.FileReadonly, wb.resource_file_service.writeFile(encoded, "forbidden", .{ .create = false, .overwrite = true }));
                if (index == 0 or index == 1) {
                    const stat = try wb.file_service_api.stat(uri);
                    try std.testing.expectEqual(@as(u64, if (index == 0) 8 else binary.len), stat.size);
                    try std.testing.expectEqual(@as(i64, 0), stat.ctime);
                    try std.testing.expect(stat.mtime > 0);
                    var raw = try wb.resource_file_service.readFile(a, encoded, 0);
                    defer raw.deinit(a);
                    try std.testing.expectEqualSlices(u8, if (index == 0) "\xff\xfeA\x00\n\x00B\x00" else binary, raw.bytes);
                } else {
                    // A staged submodule addition has a patch but no HEAD gitlink to stat.
                    try std.testing.expectError(error.FileNotFound, wb.file_service_api.stat(uri));
                }
                const outcome = try Harness.resolve(wb, uri);
                switch (index) {
                    0 => {
                        var reference = switch (outcome) {
                            .resolved => |value| value,
                            .failure => |err| return err,
                        };
                        defer reference.dispose();
                        try std.testing.expect(reference.object.isReadonly());
                        try std.testing.expectEqualStrings("utf16le_with_bom", model_resolver.documentOf(reference).encodingName());
                        try expectLine(reference.object.textEditorModel, 1, "A");
                        try expectLine(reference.object.textEditorModel, 2, "B");
                    },
                    1, 2 => switch (outcome) {
                        .resolved => |value| {
                            var reference = value;
                            reference.dispose();
                            return error.TestExpectedResourceFailure;
                        },
                        .failure => |err| try std.testing.expect(err == (if (index == 1) error.BinaryFile else error.FileNotFound)),
                    },
                    3 => {
                        var reference = switch (outcome) {
                            .resolved => |value| value,
                            .failure => |err| return err,
                        };
                        defer reference.dispose();
                        var value = try reference.object.textEditorModel.getValue(.LF, false);
                        defer value.deinit();
                        try std.testing.expect(std.mem.indexOf(u8, value.items, "Subproject commit 1111111111111111111111111111111111111111") != null);
                    },
                    else => unreachable,
                }
            }

            // Resource discovery derives the submodule URI from actual porcelain
            // status. The SCM open action resolves that virtual patch as a regular
            // read-only resource, even when no multi-diff input has acquired it.
            const provider = wb.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            const module = for (provider.groups[1].resources.items) |resource| {
                if (std.mem.eql(u8, resource.relative_path, "module")) break resource;
            } else return error.TestExpectedSubmodule;
            try std.testing.expect(module.submodule);
            try std.testing.expect(module.iface.multi_diff_original_uri == null);
            const superseded_path = try std.fs.path.join(scratch, &.{ root, "encoded.txt" });
            try wb.editor_api.requestOpenResourceUri(try git_uri.toGitUri(scratch, superseded_path, "HEAD"), "Superseded");
            try std.testing.expect(wb.editor_opening.pending_resource_open != null);
            try module.iface.open(false);
            for (0..5000) |_| {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (wb.editor_opening.pending_resource_open == null) break;
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const patch_tab = wb.activeTab() orelse return error.TestExpectedSubmodulePatch;
            try std.testing.expect(patch_tab.text_resource_input != null);
            try std.testing.expect(patch_tab.editor.isReadOnly());
            const patch_params = try git_uri.fromGitUri(scratch, patch_tab.editor.model.uri());
            try std.testing.expectEqualStrings(root, patch_params.submoduleOf.?);
            try std.testing.expectEqualStrings("index", patch_params.ref);
            var patch = try patch_tab.editor.model.getValue(.LF, false);
            defer patch.deinit();
            try std.testing.expect(std.mem.indexOf(u8, patch.items, "Subproject commit 1111111111111111111111111111111111111111") != null);

            // Initial single-diff opens use the same raw-byte codec, preserving both
            // the real Git original and the editable UTF-16 file's encoding.
            const working_path = try std.fs.path.join(scratch, &.{ root, "encoded.txt" });
            try tmp.dir.writeFile(io, .{ .sub_path = "encoded.txt", .data = "\xff\xfeA\x00\n\x00C\x00" });
            try wb.workspace_extensions.git.commands.openDiff(working_path, .head, .working);
            try pumpDiffForTests(wb);
            const tab = wb.activeTab() orelse return error.TestExpectedDiff;
            const diff = tab.diff orelse return error.TestExpectedDiff;
            try std.testing.expectEqualStrings("utf16le_with_bom", diff.widget.original_editor.getEncoding());
            try std.testing.expectEqualStrings("utf16le_with_bom", diff.widget.modified_editor.getEncoding());
            try expectLine(diff.widget.original_editor.model, 2, "B");
            try expectLine(diff.widget.modified_editor.model, 2, "C");
            try std.testing.expect(!diff.widget.modified_editor.isReadOnly());
        }

        test "Workbench: git scm integration deletion conflicts compare the base and surviving merge-index stage" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(a, root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" });
            try std.testing.expect(try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "deleted-ours.txt", .data = "base\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "deleted-theirs.txt", .data = "base\n" });
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "deleted-ours.txt", "deleted-theirs.txt" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "base" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "checkout", "-b", "test-ours" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "checkout", "-b", "test-theirs" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "deleted-ours.txt", .data = "theirs\n" });
            try tmp.dir.deleteFile(io, "deleted-theirs.txt");
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "-A" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "theirs" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "checkout", "test-ours" }));
            try tmp.dir.deleteFile(io, "deleted-ours.txt");
            try tmp.dir.writeFile(io, .{ .sub_path = "deleted-theirs.txt", .data = "ours\n" });
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "-A" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "ours" }));
            try std.testing.expect(!try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "merge", "test-theirs" }));

            const settings = try std.fs.path.join(a, &.{ root, ".git", "test-settings.json" });
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try git_fixture.init(wb);
            const provider = wb.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            try std.testing.expectEqual(@as(usize, 2), provider.groups[0].resources.items.len);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const git_uri = @import("../uri.zig");
            for ([_][]const u8{ "deleted-ours.txt", "deleted-theirs.txt" }, [_][]const u8{ "theirs", "ours" }, [_][]const u8{ "~3", "~2" }) |path, expected, stage| {
                const resource = for (provider.groups[0].resources.items) |item| {
                    if (std.mem.eql(u8, path, item.relative_path)) break item;
                } else return error.TestExpectedMergeResource;
                const comparison = resource.mergeComparison() orelse return error.TestExpectedMergeComparison;
                try std.testing.expectEqualStrings(stage, comparison.right);
                try resource.iface.open(false);
                try pumpDiffForTests(wb);
                const tab = wb.activeTab() orelse return error.TestExpectedDiff;
                const diff = tab.diff orelse return error.TestExpectedDiff;
                try std.testing.expect(diff.widget.original_editor.isReadOnly());
                try std.testing.expect(diff.widget.modified_editor.isReadOnly());
                try expectLine(diff.widget.original_editor.model, 1, "base");
                try expectLine(diff.widget.modified_editor.model, 1, expected);
                const original_params = try git_uri.fromGitUri(arena.allocator(), diff.widget.original_editor.model.uri());
                const modified_params = try git_uri.fromGitUri(arena.allocator(), diff.widget.modified_editor.model.uri());
                try std.testing.expectEqualStrings("~1", original_params.ref);
                try std.testing.expectEqualStrings(stage, modified_params.ref);
            }
        }

        test "Workbench: git scm integration keeps source control across view remounts" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{root});
            try git_fixture.init(wb);
            const provider = wb.workspace_extensions.git.model.repository orelse return error.TestExpectedRepository;
            const repository = wb.scm.service_api.?.getRepository(provider.id) orelse return error.TestExpectedRepository;
            try std.testing.expect(wb.scm.changes == null);
            try std.testing.expect(wb.scm.history == null);
            try wb.commands.execute("workbench.view.scm");
            repository.input.setValue("draft", true);
            const quick = wb.scm.quick_diff_api.?;
            for (0..2) |_| {
                wb.scm.unmountViews();
                try std.testing.expectEqual(repository, wb.scm.service_api.?.getRepository(provider.id).?);
                try std.testing.expectEqual(2, quick.providers().len);
                try wb.commands.execute("workbench.view.scm");
                try std.testing.expectEqualStrings("draft", provider.input.?.value());
                try std.testing.expectEqual(repository, wb.scm.view_service_api.?.activeRepository().?.repository);
                try std.testing.expectEqual(2, quick.providers().len);
            }
        }

        test "Workbench: git scm integration stays empty without the Git extension" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "untracked" });
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const path = try std.fs.path.join(scratch.allocator(), &.{ root, "note.txt" });
            const revision = try @import("../uri.zig").toGitUri(scratch.allocator(), path, "HEAD");
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.scm.mount();
            try std.testing.expect(!wb.file_service_api.hasProvider(revision));
            try wb.setWorkspaceFolders(&.{root});
            try wb.openPath(path);
            wb.scm.refreshActiveRepository();
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            try std.testing.expect(wb.scm.changes != null);
            try std.testing.expectEqual(0, wb.scm.service_api.?.repositoryCount());
            try std.testing.expectEqual(0, wb.workspace_extensions.git.model.repositories().len);
            try std.testing.expect(wb.workspace_extensions.git.model.git == null);
            const keys = &wb.context_keys;
            const palette = @import("../../../../vs/platform/actions/common/actions.zig").menu_ids.CommandPalette;
            for ([_][]const u8{ "git.checkout", "git.commit", "git.refresh", "git.sync", "git.viewChanges" }) |id| {
                const item = wb.commands.menus.getMenuItemPtr(palette, id).?;
                try std.testing.expect(!keys.contextMatchesRules(item.when));
            }
            try std.testing.expect(wb.workspace_extensions.git.model.workspace_binding == null);
            try std.testing.expectEqual(0, wb.workspace_extensions.git.model.pending_repository_openings.items.len);
            try std.testing.expect(!wb.file_service_api.hasProvider(revision));
        }

        test "Workbench: git scm integration coalesces hosted registrations and cancels transient handles" {
            const a = std.testing.allocator;
            const window = try TestWindow.init(a, std.testing.io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.scm.mount();
            const rpc = @import("../../../../vs/workbench/services/extensions/common/rpcProtocol.zig");
            const scm = @import("../../../../vs/workbench/contrib/scm/common/scm.zig");
            const Probe = struct {
                events: usize = 0,
                added: usize = 0,
                removed: usize = 0,
                fn notify(_: *anyopaque, _: []const u8, _: []const rpc.Arg) !void {}
                fn changed(change: scm.VisibleRepositoryChange, self: *@This()) !void {
                    self.events += 1;
                    self.added += change.added.len;
                    self.removed += change.removed.len;
                }
            };
            var probe: Probe = .{};
            const listener = try wb.scm.view_service.?.on_did_change_visible_repositories.listenDisposable(&probe, Probe.changed);
            defer listener.dispose();
            var actor: @import("../../../../vs/workbench/api/browser/mainThreadSCM.zig").MainThreadSCM = .{
                .allocator = a,
                .service = wb.scm.service_api.?.*,
                .view_service = wb.scm.view_service_api.?.*,
                .host = .{ .context = &probe, .notify = Probe.notify },
            };
            defer actor.deinit();
            try actor.attach();
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            for (1..4) |id| {
                _ = try actor.invoke("$registerSourceControl", &.{
                    .{ .json = .{ .integer = @intCast(id) } }, .{ .json = .null },
                    .{ .json = .{ .string = "fixture" } },     .{ .json = .{ .string = "Fixture" } },
                }, scratch.allocator());
            }
            try std.testing.expectEqual(0, probe.events);
            _ = try actor.invoke("$unregisterSourceControl", &.{.{ .json = .{ .integer = 2 } }}, scratch.allocator());
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            try std.testing.expectEqual(1, probe.events);
            try std.testing.expectEqual(2, probe.added);
            try std.testing.expectEqual(0, probe.removed);
            try std.testing.expectEqual(2, wb.scm.changes.?.items.count());

            // The quick pick remains open while the extension releases the
            // selected registration. Its copied text must remain readable.
            const views = wb.scm.view_service_api.?;
            const choices = try views.repositories(scratch.allocator());
            try std.testing.expectEqual(2, choices.len);
            const removed_id = try scratch.allocator().dupe(u8, choices[0].id);
            const removed_name = try scratch.allocator().dupe(u8, choices[0].provider.name);
            try wb.commands.execute("scm.setActiveProvider");
            const picker = wb.quick_access.inputService().pickerRef();
            try std.testing.expect(picker.isVisible());
            try std.testing.expectEqualStrings("auto", picker.activeItem().?.id);
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.id, removed_id)) {
                    picker.setActiveIndex(index);
                    break;
                }
            } else return error.TestExpectedProviderPick;
            try std.testing.expect(picker.activeItem().?.id.ptr != choices[0].id.ptr);
            _ = try actor.invoke("$unregisterSourceControl", &.{.{ .json = .{ .integer = 1 } }}, scratch.allocator());
            try std.testing.expect(wb.scm.service_api.?.getRepository(removed_id) == null);
            try std.testing.expectEqualStrings(removed_name, picker.activeItem().?.label);
            try std.testing.expectEqualStrings(removed_id, picker.activeItem().?.id);
            picker.accept();
            if (views.activeRepository()) |active| try std.testing.expect(!active.pinned);
            try std.testing.expectEqual(1, probe.removed);
            try std.testing.expectEqual(1, wb.scm.changes.?.items.count());
        }

        test "Workbench: git scm integration discovers Git URI repositories in empty windows and multi-root workspaces" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var first = std.testing.tmpDir(.{});
            defer first.cleanup();
            var second = std.testing.tmpDir(.{});
            defer second.cleanup();
            var first_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var second_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const roots = [_][]const u8{
                first_buffer[0..try first.dir.realPath(io, &first_buffer)],
                second_buffer[0..try second.dir.realPath(io, &second_buffer)],
            };
            for ([_]std.Io.Dir{ first.dir, second.dir }, roots, [_][]const u8{ "first base\n", "second base\n" }) |dir, root, text| {
                if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
                _ = try runGitTest(a, root, &.{ "config", "user.name", "Test User" });
                _ = try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" });
                try std.testing.expect(try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" }));
                try dir.writeFile(io, .{ .sub_path = "same.txt", .data = text });
                try std.testing.expect(try runGitTest(a, root, &.{ "add", "same.txt" }));
                try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "base" }));
            }
            // Discovery must also work when the revision resource has no on-disk file.
            try first.dir.deleteFile(io, "same.txt");
            try second.dir.writeFile(io, .{ .sub_path = "same.txt", .data = "second working\n" });
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            const settings = try std.fs.path.join(scratch, &.{ roots[0], ".git", "test-settings.json" });
            const paths = [_][]const u8{
                try std.fs.path.join(scratch, &.{ roots[0], "same.txt" }),
                try std.fs.path.join(scratch, &.{ roots[1], "same.txt" }),
            };
            const git_uri = @import("../uri.zig");
            const uris = [_]std.Uri{
                try git_uri.toGitUri(scratch, paths[0], "HEAD"),
                try git_uri.toGitUri(scratch, paths[1], "HEAD"),
            };
            for ([_]bool{ true, false }) |empty_window| {
                const window = try TestWindow.init(a, io, &.{}, 100, 30);
                defer window.deinit();
                const wb = window.workbench;
                try wb.setUserSettingsPaths(&.{settings});
                try wb.setUserConfigurationValue("scm.countBadge", .{ .string = "all" });
                try restoreContributions(wb);
                try wb.scm.mount();
                if (!empty_window) {
                    try wb.setWorkspaceFolders(&roots);
                    try git_fixture.init(wb);
                    // Workspace scans can finish in either order. Start with the same
                    // visible order and focus as sequential Git URI discovery below.
                    const service = wb.scm.service_api.?;
                    const first_repo = service.getRepository(wb.workspace_extensions.git.model.repositoryForRoot(roots[0]).?.id).?;
                    const second_repo = service.getRepository(wb.workspace_extensions.git.model.repositoryForRoot(roots[1]).?.id).?;
                    try wb.scm.view_service.?.setVisibleRepositories(&.{ first_repo.*, second_repo.* });
                    wb.scm.view_service_api.?.focus(first_repo);
                } else {
                    try git_fixture.enableUriDiscovery(wb);
                    try std.testing.expectEqual(@as(usize, 0), wb.workspace_extensions.git.model.repositories().len);
                    const Probe = struct {
                        calls: usize = 0,
                        fn complete(context: *anyopaque, result: @import("../../../../vs/editor/common/services/resolverService.zig").ModelReferenceResult) void {
                            const self: *@This() = @ptrCast(@alignCast(context));
                            self.calls += 1;
                            if (result == .resolved) {
                                var reference = result.resolved;
                                reference.dispose();
                            }
                        }
                    };
                    var probe: Probe = .{};
                    const canceled = try wb.text_model_api.createModelReference(uris[0], .{ .context = &probe, .complete = Probe.complete });
                    try std.testing.expectEqual(@as(usize, 0), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.provider.pending_discoveries.items.len);
                    canceled.cancel();
                    for (0..5000) |_| {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (wb.workspace_extensions.git.provider.pending_discoveries.items.len == 0) break;
                        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                    try std.testing.expectEqual(@as(usize, 0), probe.calls);
                    try std.testing.expectEqual(@as(usize, 0), wb.workspace_extensions.git.provider.pending_discoveries.items.len);
                    try std.testing.expectEqual(@as(usize, 0), wb.workspace_extensions.git.model.repositories().len);
                }
                // Both the stat and read paths use the model's get-or-open lifecycle.
                const first_stat = try wb.file_service_api.stat(uris[0]);
                try std.testing.expectEqual(@as(u64, "first base\n".len), first_stat.size);
                try wb.editor_api.requestOpenResourceUri(uris[1], "Second revision");
                if (empty_window) {
                    // Capture does not discover or publish a repository on the UI
                    // thread. The worker completion registers the SCM sources.
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.provider.pending_discoveries.items.len);
                }
                for (0..5000) |_| {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    if (wb.editor_opening.pending_resource_open == null) break;
                    std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                }
                const tab = wb.activeTab() orelse return error.TestExpectedRevision;
                try expectLine(tab.editor.model, 1, "second base");
                try std.testing.expectEqual(@as(usize, 2), wb.workspace_extensions.git.model.repositories().len);
                try std.testing.expectEqual(@as(usize, 2), wb.scm.service_api.?.repositoryCount());
                const second_provider = wb.workspace_extensions.git.model.getRepository(paths[1]) orelse return error.TestExpectedRepository;
                try std.testing.expectEqualStrings(roots[1], second_provider.root);
                try std.testing.expectEqual(second_provider, wb.workspace_extensions.git.model.repositoryForRoot(roots[1]).?);
                const second_uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = paths[1] } };
                const quick = try wb.scm.quick_diff_api.?.getQuickDiffs(a, second_uri, "plaintext", true);
                defer {
                    for (quick) |*value| value.deinit(a);
                    a.free(quick);
                }
                try std.testing.expectEqual(@as(usize, 1), quick.len);
                try std.testing.expect(std.mem.startsWith(u8, quick[0].id, second_provider.id));

                // The actual registered group action receives the selected repository's
                // resource group, not the first repository's group sharing its ID.
                const group = second_provider.interface().groups()[2];
                const command_argument = @import("../../../../vs/platform/commands/common/commands.zig").CommandArgument;
                const resource_group = @import("../../../../vs/workbench/contrib/scm/common/scm.zig").ISCMResourceGroup;
                try std.testing.expect(try wb.commands.platform.executeWithArgument("git.viewChanges", command_argument.from(resource_group, group)));
                for (0..5000) |_| {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    if (wb.activeTab()) |active| if (multi_diff_editor_mod.fromTab(active)) |multi| {
                        if (!multi.input.isResolvingDocuments() and !multi.widget.getViewModel().?.isLoading()) break;
                    };
                    std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                }
                const multi = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiff;
                const entry = multi.widget.getViewModel().?.items()[0];
                try expectLine(entry.original.model, 1, "second base");
                try expectLine(entry.modified.model, 1, "second working");

                // The active repository follows the latest real file editor or SCM
                // focus event. Virtual diff inputs do not discard the last selection.
                const first_provider = wb.workspace_extensions.git.model.repositoryForRoot(roots[0]).?;
                const scm_view_service = wb.scm.view_service_api.?;
                const first_scm = wb.scm.service_api.?.getRepository(first_provider.id).?;
                const second_scm = wb.scm.service_api.?.getRepository(second_provider.id).?;
                try std.testing.expect(scm_view_service.activeRepository().?.repository == first_scm);
                try std.testing.expectEqual(first_provider.interface().historyProvider(), wb.scm.history.?.provider);
                try std.testing.expectEqual(first_provider.count() + second_provider.count(), wb.scm.activity.?.count);

                // Selecting one repository changes the tree and badge without
                // unregistering either provider. Only visible groups have listeners.
                const second_group = second_provider.interface().groups()[2];
                const subscriptions = second_group.on_did_change_resources.listenerCount();
                try std.testing.expect(subscriptions > 0);
                try wb.setUserConfigurationValue("scm.repositories.selectionMode", .{ .string = "single" });
                try std.testing.expectEqual(@as(usize, 2), wb.scm.service_api.?.repositoryCount());
                try std.testing.expectEqual(@as(usize, 1), scm_view_service.visibleRepositories().len);
                const selectable = try scm_view_service.repositories(a);
                defer a.free(selectable);
                try std.testing.expectEqual(2, selectable.len);
                // Discovery can finish in either order. The picker follows
                // the provider registry even in single-selection mode.
                for (wb.scm.service_api.?.repositories(), selectable) |registered, choice| {
                    try std.testing.expectEqual(wb.scm.service_api.?.getRepository(registered.id).?, choice);
                }
                try std.testing.expect(selectable[0] != selectable[1]);
                try std.testing.expectEqualStrings(first_scm.id, scm_view_service.visibleRepositories()[0].id);
                try std.testing.expectEqual(subscriptions - 1, second_group.on_did_change_resources.listenerCount());
                try std.testing.expectEqual(first_provider.count(), wb.scm.activity.?.count);
                try wb.scm.view_service.?.setVisibleRepositories(&.{second_scm.*});
                try std.testing.expect(scm_view_service.focusedRepository() == second_scm);
                try std.testing.expectEqual(subscriptions, second_group.on_did_change_resources.listenerCount());
                try std.testing.expectEqual(second_provider.count(), wb.scm.activity.?.count);
                try wb.setUserConfigurationValue("scm.repositories.selectionMode", .{ .string = "multiple" });
                try std.testing.expectEqual(@as(usize, 2), scm_view_service.visibleRepositories().len);
                try std.testing.expectEqual(first_provider.count() + second_provider.count(), wb.scm.activity.?.count);
                scm_view_service.focus(first_scm);
                try wb.editor_api.openEditor(paths[1], .{});
                try std.testing.expect(scm_view_service.activeRepository().?.repository == second_scm);
                try std.testing.expectEqual(second_provider, wb.workspace_extensions.git.model.repository.?);
                try std.testing.expectEqual(second_provider.interface().historyProvider(), wb.scm.history.?.provider);
                try wb.setUserConfigurationValue("scm.countBadge", .{ .string = "focused" });
                try std.testing.expectEqual(second_provider.count(), wb.scm.activity.?.count);

                // Two visible repositories publish the provider chooser next to
                // `status.scm.0`; picking a repository pins it and Auto unpins.
                const provider_entry = wb.statusbar.main_part.model.findEntry("status.scm.provider") orelse return error.TestExpectedStatusEntry;
                try std.testing.expectEqualStrings("scm.setActiveProvider", provider_entry.item.entry.command.?.id);
                try std.testing.expect(std.mem.indexOf(u8, provider_entry.item.text(), second_provider.interface().name) != null);
                var provider_frame: std.Io.Writer.Allocating = .init(a);
                defer provider_frame.deinit();
                try renderFrame(wb, &provider_frame.writer);
                const provider_row = try wb.ui_window.grid().rowText(a, wb.statusbar.main_part.rect.y.snap());
                defer a.free(provider_row);
                try std.testing.expect(std.mem.indexOf(u8, provider_row, "\u{25a3} ") != null);
                try std.testing.expect(try clickStatusEntry(wb, "status.scm.provider"));
                const provider_picker = wb.quick_access.inputService().pickerRef();
                try std.testing.expect(provider_picker.isVisible());
                var repository_index: ?usize = null;
                for (provider_picker.items.items, 0..) |item, index| {
                    if (item == .item and std.mem.eql(u8, item.item.id, second_provider.id)) {
                        repository_index = index;
                        break;
                    }
                }
                provider_picker.setActiveIndex(repository_index orelse return error.TestExpectedProviderPick);
                provider_picker.accept();
                try std.testing.expect(scm_view_service.activeRepository().?.pinned);
                try std.testing.expect(scm_view_service.activeRepository().?.repository == second_scm);

                try renderFrame(wb, &provider_frame.writer);
                const pinned_row = try wb.ui_window.grid().rowText(a, wb.statusbar.main_part.rect.y.snap());
                defer a.free(pinned_row);
                try std.testing.expect(std.mem.indexOf(u8, pinned_row, "\u{25a3}* ") != null);
                try std.testing.expect(try clickStatusEntry(wb, "status.scm.provider"));
                const auto_picker = wb.quick_access.inputService().pickerRef();
                try std.testing.expect(auto_picker.isVisible());
                var auto_index: ?usize = null;
                for (auto_picker.items.items, 0..) |item, index| {
                    if (item == .item and std.mem.eql(u8, item.item.id, "auto")) {
                        auto_index = index;
                        break;
                    }
                }
                auto_picker.setActiveIndex(auto_index orelse return error.TestExpectedAutoPick);
                auto_picker.accept();
                try std.testing.expect(!scm_view_service.activeRepository().?.pinned);
                try std.testing.expect(scm_view_service.activeRepository().?.repository == second_scm);

                scm_view_service.focus(first_scm);
                try std.testing.expectEqual(first_provider, wb.workspace_extensions.git.model.repository.?);
                try std.testing.expectEqual(first_provider.interface().historyProvider(), wb.scm.history.?.provider);
                scm_view_service.pinActiveRepository(first_scm);
                scm_view_service.focus(second_scm);
                try std.testing.expect(scm_view_service.activeRepository().?.pinned);
                try std.testing.expectEqual(first_provider, wb.workspace_extensions.git.model.repository.?);
                scm_view_service.pinActiveRepository(null);
                try std.testing.expectEqual(second_provider, wb.workspace_extensions.git.model.repository.?);
                try std.testing.expectEqual(second_provider.interface().historyProvider(), wb.scm.history.?.provider);
                try std.testing.expect(!scm_view_service.activeRepository().?.pinned);

                if (!empty_window) {
                    const context = wb.workspace;
                    const changes_view = wb.scm.changes.?;
                    const graph_view = wb.scm.history.?;
                    const container = wb.scm.container.?;
                    try wb.setWorkspaceFolders(&.{roots[1]});
                    try std.testing.expect(wb.workspace == context);
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expect(wb.workspace_extensions.git.model.repositoryForRoot(roots[0]) == null);
                    try std.testing.expect(wb.workspace_extensions.git.model.git.?.repositoryForRoot(roots[0]) == null);
                    try std.testing.expectEqual(second_provider, wb.workspace_extensions.git.model.repository.?);
                    try std.testing.expectEqual(@as(usize, 1), wb.scm.service_api.?.repositoryCount());
                    const removed_quick = try wb.scm.quick_diff_api.?.getQuickDiffs(a, .{ .scheme = "file", .path = .{ .raw = paths[0] } }, "plaintext", true);
                    defer {
                        for (removed_quick) |*provider| provider.deinit(a);
                        a.free(removed_quick);
                    }
                    try std.testing.expectEqual(@as(usize, 0), removed_quick.len);

                    // A visible multi-diff owns multiple real text models even when
                    // the regular file editor has been closed. Keep its repository
                    // when the workspace no longer contains any folders.
                    try wb.commands.execute("workbench.action.closeActiveEditor");
                    try std.testing.expect(multi_diff_editor_mod.fromTab(wb.activeTab().?) != null);
                    try wb.setWorkspaceFolders(&.{});
                    try std.testing.expectEqual(second_provider, wb.workspace_extensions.git.model.repositoryForRoot(roots[1]).?);

                    // Cancel an added workspace-folder capture before a reply may
                    // publish, then reopen that root normally on a later event.
                    try wb.setWorkspaceFolders(&.{roots[0]});
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.pending_repository_openings.items.len);
                    try wb.setWorkspaceFolders(&.{});
                    try std.testing.expectEqual(@as(usize, 0), wb.workspace_extensions.git.model.pending_repository_openings.items.len);
                    // Canceling joins the discovery future and removes its posted
                    // completion; no detached reply remains to drain.
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    try std.testing.expect(wb.workspace_extensions.git.model.repositoryForRoot(roots[0]) == null);

                    try wb.setWorkspaceFolders(&.{roots[0]});
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.pending_repository_openings.items.len);
                    for (0..5000) |_| {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (wb.workspace_extensions.git.model.pending_repository_openings.items.len == 0) break;
                        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                    try std.testing.expectEqual(@as(usize, 2), wb.workspace_extensions.git.model.repositories().len);
                    const reopened_first = wb.workspace_extensions.git.model.repositoryForRoot(roots[0]).?;
                    try std.testing.expectEqual(@as(usize, 1), reopened_first.count());
                    try std.testing.expect(wb.scm.changes.? == changes_view and wb.scm.history.? == graph_view and wb.scm.container.? == container);

                    // Removing the workspace after all editors close clears the
                    // active repository and Graph but retains the SCM view owners.
                    try wb.setWorkspaceFolders(&roots);
                    try wb.commands.execute("workbench.action.closeAllEditors");
                    try wb.setWorkspaceFolders(&.{roots[0]});
                    try std.testing.expect(wb.workspace_extensions.git.model.repositoryForRoot(roots[1]) == null);
                    try std.testing.expectEqual(reopened_first, wb.workspace_extensions.git.model.repository.?);
                    try std.testing.expectEqual(reopened_first.interface().historyProvider(), graph_view.provider);
                    try wb.setWorkspaceFolders(&.{});
                    try std.testing.expectEqual(@as(usize, 0), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expectEqual(@as(usize, 0), wb.scm.service_api.?.repositoryCount());
                    try std.testing.expect(scm_view_service.activeRepository() == null);
                    try std.testing.expect(graph_view.provider == null);
                    try std.testing.expectEqual(@as(usize, 0), wb.scm.activity.?.count);
                    try std.testing.expect(wb.scm.changes.? == changes_view and wb.scm.history.? == graph_view and wb.scm.container.? == container);
                }
            }
        }

        test "Workbench: Git activation keeps command and provider bindings through enablement changes" {
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try seedFile(allocator, std.testing.io, &tmp, "settings.json", "{\"git.enabled\":false}\n");
            defer allocator.free(settings);
            const window = try TestWindow.initWithOptions(allocator, std.testing.io, &.{}, 80, 24, .{ .initial_user_settings_paths = &.{settings} }, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try git_fixture.init(wb);
            const extension = &wb.workspace_extensions.git;
            try std.testing.expect(wb.workspace_extensions.git_base != null);
            const entries = wb.builtin_host.extensions.entries.items;
            try std.testing.expect(entries.len >= 2);
            try std.testing.expectEqualStrings("vscode.git-base", entries[entries.len - 2].extension.id);
            try std.testing.expectEqualStrings("vscode.git", entries[entries.len - 1].extension.id);
            try git_fixture.init(wb);
            try std.testing.expectEqual(entries.len, wb.builtin_host.extensions.entries.items.len);
            try std.testing.expect(wb.scm.changes == null);
            try std.testing.expectEqual(&wb.language_extensions.features.?.folding_range_provider, wb.workspace_extensions.git_base.?.features.folding_range_provider);
            const model = &extension.model;
            const changed = wb.scm.view_service_api.?.on_did_change_active_repository;
            const initial = changed.listenerCount();
            try std.testing.expect(!extension.enabled);
            try std.testing.expect(extension.provider.registration == null);
            try std.testing.expect(model.workspace_listener == null);
            for (0..2) |_| {
                try wb.setUserConfigurationValue("git.enabled", .{ .bool = true });
                try std.testing.expect(extension.enabled);
                try std.testing.expectEqual(initial + 1, changed.listenerCount());
                try std.testing.expect(extension.provider.registration != null);
                try std.testing.expect(model.workspace_listener != null);
                try std.testing.expectEqual(model, extension.commands.model);
                try std.testing.expectEqual(model, extension.provider.model);

                try wb.setUserConfigurationValue("git.enabled", .{ .bool = false });
                try std.testing.expect(!extension.enabled);
                try std.testing.expectEqual(initial, changed.listenerCount());
                try std.testing.expect(extension.provider.registration == null);
                try std.testing.expect(model.workspace_listener == null);
            }
        }

        test "Workbench: git scm integration excludes unchanged submodule trees and discovers initialized submodules after status" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            try tmp.dir.createDirPath(io, "module");
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            const child_root = try std.fs.path.join(scratch, &.{ root, "module" });
            const child_path = try std.fs.path.join(scratch, &.{ child_root, "child.txt" });
            try std.testing.expect(try runGitTest(a, child_root, &.{"init"}));
            for ([_][]const u8{ root, child_root }) |repository_root| {
                _ = try runGitTest(a, repository_root, &.{ "config", "user.name", "Test User" });
                _ = try runGitTest(a, repository_root, &.{ "config", "user.email", "test@example.com" });
                try std.testing.expect(try runGitTest(a, repository_root, &.{ "config", "core.autocrlf", "false" }));
            }
            try tmp.dir.writeFile(io, .{ .sub_path = "module/child.txt", .data = "child base\n" });
            try std.testing.expect(try runGitTest(a, child_root, &.{ "add", "child.txt" }));
            try std.testing.expect(try runGitTest(a, child_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "child" }));
            try tmp.dir.writeFile(io, .{ .sub_path = ".gitmodules", .data = "[submodule \"module\"]\npath = module\nurl = ../local-module\n" });
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "advice.addEmbeddedRepo=false", "add", ".gitmodules", "module" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "parent" }));
            const settings = try std.fs.path.join(scratch, &.{ root, ".git", "test-settings.json" });
            for ([_]bool{ false, true }) |detect| {
                const window = try TestWindow.init(a, io, &.{}, 100, 30);
                defer window.deinit();
                const wb = window.workbench;
                try wb.setUserSettingsPaths(&.{settings});
                try wb.setWorkspaceFolders(&.{root});
                // Isolate status-driven submodule detection from the initial folder scan.
                try wb.setUserConfigurationValue("git.autoRepositoryDetection", .{ .bool = false });
                try wb.setUserConfigurationValue("git.detectSubmodules", .{ .bool = detect });
                try git_fixture.init(wb);
                try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.repositories().len);
                const parent = wb.workspace_extensions.git.model.repository.?;
                try std.testing.expectEqual(@as(usize, 1), parent.repository.stateRef().submodules.len);
                try std.testing.expectEqual(@as(usize, 0), parent.count());
                try std.testing.expect(parent.containsSubmodule(child_path));
                try std.testing.expect(wb.workspace_extensions.git.model.getRepository(child_path) == null);
                const child_uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = child_path } };
                const before = try wb.scm.quick_diff_api.?.getQuickDiffs(a, child_uri, "plaintext", true);
                defer {
                    for (before) |*quick| quick.deinit(a);
                    a.free(before);
                }
                try std.testing.expectEqual(@as(usize, 0), before.len);
                if (detect) {
                    _ = wb.workspace_extensions.git.model.repository_scan_task.at orelse return error.TestExpectedSubmoduleScan;
                    for (0..1000) |_| {
                        const deadline = wb.workspace_extensions.git.model.repository_scan_task.at orelse break;
                        _ = wb.window_events.dispatch(deadline);
                    }
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.pending_repository_openings.items.len);
                    for (0..5000) |_| {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (wb.workspace_extensions.git.model.pending_repository_openings.items.len == 0) break;
                        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                    try std.testing.expectEqual(@as(usize, 2), wb.workspace_extensions.git.model.repositories().len);
                    const child = wb.workspace_extensions.git.model.getRepository(child_path) orelse return error.TestExpectedSubmoduleRepository;
                    try std.testing.expectEqualStrings(child_root, child.root);
                    const quick = try wb.scm.quick_diff_api.?.getQuickDiffs(a, child_uri, "plaintext", true);
                    defer {
                        for (quick) |*value| value.deinit(a);
                        a.free(quick);
                    }
                    try std.testing.expectEqual(@as(usize, 1), quick.len);
                    try std.testing.expect(std.mem.startsWith(u8, quick[0].id, child.id));
                    const uri = try @import("../uri.zig").toGitUri(scratch, child_path, "HEAD");
                    try wb.editor_api.requestOpenResourceUri(uri, "Child revision");
                    for (0..5000) |_| {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (wb.editor_opening.pending_resource_open == null) break;
                        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                    try expectLine(wb.activeTab().?.editor.model, 1, "child base");
                } else try std.testing.expect(wb.workspace_extensions.git.model.repository_scan_task.at == null);
            }
        }

        test "Workbench: git scm integration discovers linked worktrees from status according to configuration and limit" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "main");
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const base = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            const root = try std.fs.path.join(scratch, &.{ base, "main" });
            const child_root = try std.fs.path.join(scratch, &.{ base, "linked worktree" });
            const child_path = try std.fs.path.join(scratch, &.{ child_root, "file.txt" });
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(a, root, &.{ "config", "user.name", "Test User" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "config", "user.email", "test@example.com" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "config", "core.autocrlf", "false" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "main/file.txt", .data = "main base\n" });
            try std.testing.expect(try runGitTest(a, root, &.{ "add", "file.txt" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "main" }));
            try std.testing.expect(try runGitTest(a, root, &.{ "worktree", "add", "-b", "linked-branch", child_root }));
            // A directory left behind by an incomplete worktree is ignored.
            try tmp.dir.createDirPath(io, "main/.git/worktrees/incomplete");
            const settings = try std.fs.path.join(scratch, &.{ root, ".git", "test-settings.json" });
            const cases = [_]struct { detect: bool, limit: i64, count: usize }{
                .{ .detect = false, .limit = 50, .count = 1 },
                .{ .detect = true, .limit = 1, .count = 1 },
                .{ .detect = true, .limit = 50, .count = 2 },
            };
            for (cases) |case| {
                const window = try TestWindow.init(a, io, &.{}, 100, 30);
                defer window.deinit();
                const wb = window.workbench;
                try wb.setUserSettingsPaths(&.{settings});
                try wb.setWorkspaceFolders(&.{root});
                try wb.setUserConfigurationValue("git.detectWorktrees", .{ .bool = case.detect });
                try wb.setUserConfigurationValue("git.detectWorktreesLimit", .{ .integer = case.limit });
                try git_fixture.init(wb);
                try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.repositories().len);
                const parent = wb.workspace_extensions.git.model.repository.?;
                const state = parent.repository.stateRef();
                try std.testing.expect(!state.is_worktree);
                try std.testing.expectEqual(@as(usize, 2), state.worktrees.len);
                try std.testing.expect(state.worktrees[0].main and !state.worktrees[0].detached);
                try std.testing.expectEqualStrings(root, state.worktrees[0].path);
                try std.testing.expect(!state.worktrees[1].main and !state.worktrees[1].detached);
                try std.testing.expectEqualStrings(child_root, state.worktrees[1].path);
                try std.testing.expectEqualStrings("refs/heads/linked-branch", state.worktrees[1].ref);
                if (case.detect) {
                    _ = wb.workspace_extensions.git.model.repository_scan_task.at orelse return error.TestExpectedWorktreeScan;
                    for (0..1000) |_| {
                        const deadline = wb.workspace_extensions.git.model.repository_scan_task.at orelse break;
                        _ = wb.window_events.dispatch(deadline);
                    }
                    try std.testing.expect(wb.workspace_extensions.git.model.repository_scan_task.at == null);
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expectEqual(case.count - 1, wb.workspace_extensions.git.model.pending_repository_openings.items.len);
                    for (0..5000) |_| {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        // Linked worktrees are siblings of the trusted workspace.
                        if (wb.workspace_extensions.git.prompts.count() != 0) {
                            try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.prompts.count());
                            wb.dialog_service.model.close(0);
                        }
                        if (wb.workspace_extensions.git.model.pending_repository_openings.items.len == 0) break;
                        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                } else try std.testing.expect(wb.workspace_extensions.git.model.repository_scan_task.at == null);
                try std.testing.expectEqual(case.count, wb.workspace_extensions.git.model.repositories().len);
                if (case.count == 2) {
                    const child = wb.workspace_extensions.git.model.getRepository(child_path) orelse return error.TestExpectedWorktreeRepository;
                    try std.testing.expectEqualStrings(child_root, child.root);
                    try std.testing.expect(child.repository.stateRef().is_worktree);
                    try std.testing.expect(wb.workspace_extensions.git.model.repository_scan_task.at == null);
                    const child_uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = child_path } };
                    const quick = try wb.scm.quick_diff_api.?.getQuickDiffs(a, child_uri, "plaintext", true);
                    defer {
                        for (quick) |*value| value.deinit(a);
                        a.free(quick);
                    }
                    try std.testing.expectEqual(@as(usize, 1), quick.len);
                    try std.testing.expect(std.mem.startsWith(u8, quick[0].id, child.id));

                    // The same status event discovers a new detached worktree after
                    // the initial registration, without replacing either provider.
                    const detached_root = try std.fs.path.join(scratch, &.{ base, "detached" });
                    try std.testing.expect(try runGitTest(a, root, &.{ "worktree", "add", "--detach", detached_root, "HEAD" }));
                    try parent.refresh();
                    const updated = parent.repository.stateRef();
                    try std.testing.expectEqual(@as(usize, 3), updated.worktrees.len);
                    var found_detached = false;
                    for (updated.worktrees) |worktree| {
                        if (std.mem.eql(u8, worktree.path, detached_root)) {
                            try std.testing.expect(worktree.detached and !worktree.main);
                            try std.testing.expect(!std.mem.startsWith(u8, worktree.ref, "refs/"));
                            found_detached = true;
                        }
                    }
                    try std.testing.expect(found_detached);
                    for (0..1000) |_| {
                        const refresh_deadline = wb.workspace_extensions.git.model.repository_scan_task.at orelse break;
                        _ = wb.window_events.dispatch(refresh_deadline);
                    }
                    try std.testing.expectEqual(@as(usize, 2), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.model.pending_repository_openings.items.len);
                    for (0..5000) |_| {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        // Linked worktrees are siblings of the trusted workspace.
                        if (wb.workspace_extensions.git.prompts.count() != 0) {
                            try std.testing.expectEqual(@as(usize, 1), wb.workspace_extensions.git.prompts.count());
                            wb.dialog_service.model.close(0);
                        }
                        if (wb.workspace_extensions.git.model.pending_repository_openings.items.len == 0) break;
                        std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                    }
                    try std.testing.expectEqual(@as(usize, 3), wb.workspace_extensions.git.model.repositories().len);
                    try std.testing.expect(wb.workspace_extensions.git.model.repositoryForRoot(root).? == parent);
                    try std.testing.expect(wb.workspace_extensions.git.model.repositoryForRoot(child_root).? == child);
                }
            }
        }

        test "Workbench: git scm integration fixture discovers repository without blocking and attaches SCM on dispatch" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            _ = try runGitTest(allocator, root, &.{ "config", "user.name", "Async Git Test" });
            _ = try runGitTest(allocator, root, &.{ "config", "user.email", "async@example.invalid" });
            try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "hello\n" });
            _ = try runGitTest(allocator, root, &.{ "add", "note.txt" });
            _ = try runGitTest(allocator, root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" });

            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{
                .initial_workspace_folders = &.{root},
            }, null);
            defer window.deinit();
            const workbench = window.workbench;

            try git_fixture.initAsync(workbench);
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            while (workbench.workspace_extensions.git.model.repository == null and time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (workbench.workspace_extensions.git.model.repository == null) std.Io.sleep(workbench.async_io, .fromMilliseconds(5), .awake) catch {};
            }
            try std.testing.expect(workbench.workspace_extensions.git.model.repository != null);
            try std.testing.expectEqual(1, workbench.scm.service_api.?.repositoryCount());
            try std.testing.expect(workbench.scm.changes == null);
            try workbench.commands.execute("workbench.view.scm");
            try std.testing.expect(workbench.scm.changes != null);
            const changes = workbench.scm.changes.?;
            try std.testing.expectEqual(1, changes.items.count());
            // Close before the next window turn can publish the queued add.
            const repository = workbench.workspace_extensions.git.model.repository.?;
            repository.unregisterSourceControl();
            try std.testing.expectEqual(0, changes.items.count());
            try std.testing.expectEqual(0, workbench.scm.quick_diff_api.?.providers().len);
        }

        test "Workbench: shutdown disposes Quick Diff while the decorated editor is alive" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
            if (!try runGitTest(a, root, &.{"init"})) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "pub fn main() void {}\n" });
            const path = try std.fs.path.join(a, &.{ root, "main.zig" });
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            const editor = wb.activeTab().?.editor;
            try std.testing.expect(wb.quick_diff.instance == null);
            try restoreContributions(wb);
            try std.testing.expect(wb.quick_diff.instance != null);
            try std.testing.expectEqual(@as(usize, 0), editor.lineDecorationsWidth());
            try git_fixture.init(wb);
            try std.testing.expect(editor.lineDecorationsWidth() > 0);
            wb.lifecycle.shutdown(.quit);
            try std.testing.expectEqual(@as(usize, 0), editor.lineDecorationsWidth());
            try std.testing.expect(wb.quick_diff.instance == null);
            try std.testing.expect(wb.core.instantiation_ready);
        }

        test "Workbench: Git diff reads the resolved working document without a file tab" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
            if (!try runGitTest(allocator, root, &.{"init"})) return error.SkipZigTest;
            try tmp.dir.writeFile(io, .{ .sub_path = "working.txt", .data = "old\x00binary" });
            const path = try std.fs.path.join(allocator, &.{ root, "working.txt" });
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.initSidebar(root);
            pumpSidebarForTests(wb);
            try git_fixture.init(wb);

            // Only the resolver holds a text document. A disk read would encounter
            // binary content and fail the comparison with the empty side.
            const uri = std.Uri{ .scheme = "file", .path = .{ .raw = path } };
            var reference = try wb.text_model_api.createModelFromText(uri, path, "live text\n", null, false);
            defer reference.dispose();
            try std.testing.expect(wb.findOpenInput(path) == null);
            try wb.workspace_extensions.git.commands.openDiff(path, .empty, .working);
            try pumpDiffForTests(wb);
            const tab = wb.activeTab() orelse return error.MissingWorkingDiff;
            const diff = tab.diff orelse return error.MissingWorkingDiff;
            try std.testing.expectEqual(reference.object.textEditorModel, diff.widget.modified_editor.model);
            try expectLine(diff.widget.modified_editor.model, 1, "live text");
        }
    };
}
