// Port of the editor command cases in vscode/extensions/git/src/test/smoke.test.ts.
// The terminal uses its built-in Git provider and a temporary working tree.
// A text editor exercises the open-change/open-file round trip.
const std = @import("std");
const CommandArgument = @import("../../../../vs/platform/commands/common/commands.zig").CommandArgument;
const ui = @import("ui");
const builtin = @import("builtin");
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const Allocator = std.mem.Allocator;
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
    };
}
