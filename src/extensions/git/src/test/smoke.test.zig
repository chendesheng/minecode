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
const fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");

pub fn Tests(comptime Host: type, comptime factory: anytype, comptime git_fixture: type, comptime native: type) type {
    const TestWindow = fixture.TestWindow(Host.TerminalWorkbench, factory);
    const clickStatusEntry = TestWindow.clickStatusEntry;
    const closeQuickAccess = TestWindow.closeQuickAccess;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const restoreContributions = TestWindow.restoreContributions;
    const runGitTest = git_fixture.runGitTest;
    const captureGitTest = git_fixture.captureGitTest;
    const pumpGitOperations = git_fixture.pumpGitOperations;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const Workbench = Host.TerminalWorkbench;
    const seedFile = fixture.seedFile;
    const expectLine = fixture.expectLine;
    const pumpDiffForTests = git_fixture.pumpDiffForTests;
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
            const repository = wb.git_extension.model.repository.?;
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

            const provider = workbench.git_extension.model.repository.?;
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

            const provider = workbench.git_extension.model.repository orelse return error.TestExpectedRepository;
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

            const provider = workbench.git_extension.model.repository orelse return error.TestExpectedRepository;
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

            const provider = workbench.git_extension.model.repository orelse return error.TestExpectedRepository;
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
            try git_fixture.init(workbench);
            const keys = workbench.context_keys.interface();

            const provider = workbench.git_extension.model.repository orelse return error.TestExpectedRepository;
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
            try git_fixture.init(workbench);
            const provider = workbench.git_extension.model.repository.?;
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
            var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = col + 1, .y = row };
            try std.testing.expect(try tab.handleDiffMouse(&click));
            click.kind = .up;
            try std.testing.expect(try tab.handleDiffMouse(&click));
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
            click = .{ .kind = .down, .button = .left, .x = widget.paneWidths().toolbarLeft(widget.sideBySide()) + 1, .y = last_row };
            try std.testing.expect(try tab.handleDiffMouse(&click));
            click.kind = .up;
            try std.testing.expect(try tab.handleDiffMouse(&click));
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
            click = .{ .kind = .down, .button = .left, .x = revert_col, .y = revert_row };
            try std.testing.expect(try tab.handleDiffMouse(&click));
            click.kind = .up;
            try std.testing.expect(try tab.handleDiffMouse(&click));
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
            try workbench.openDiff(path, .head, .index);
            try pumpDiffForTests(workbench);
            const widget = workbench.activeTab().?.diff.?.widget;
            const cli = workbench.git_extension.model.repository.?.git.?;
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
            const provider = workbench.git_extension.model.repository orelse return error.TestExpectedRepository;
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
            const provider = workbench.git_extension.model.repository.?;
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
    };
}
