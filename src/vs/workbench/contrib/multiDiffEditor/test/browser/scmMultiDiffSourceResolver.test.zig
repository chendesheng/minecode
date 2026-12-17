// Port of `src/vs/workbench/contrib/multiDiffEditor/test/browser/scmMultiDiffSourceResolver.test.ts`.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const URI = @import("../../../../../base/common/uri.zig").URI;
const std_uri = @import("../../../../../base/common/stdUri.zig");
const scm = @import("../../../scm/common/scm.zig");
const history = @import("../../../scm/common/history.zig");
const observableModule = @import("../../../../../base/common/observableInternal/observables/observableValue.zig");
const SCMService = @import("../../../scm/common/scmService.zig").SCMService;
const activity = @import("../../../../services/activity/browser/activityService.zig");
const resolvers = @import("../../browser/scmMultiDiffSourceResolver.zig");
const SourceService = @import("../../browser/multiDiffSourceResolverService.zig").MultiDiffSourceResolverService;
const root = if (@import("builtin").os.tag == .windows) "C:\\repository" else "/repository";

const TestProvider = struct {
    provider: scm.ISCMProvider = undefined,
    group: scm.ISCMResourceGroup = undefined,
    groups: [1]*scm.ISCMResourceGroup = undefined,
    entries: [3]scm.ISCMResource = undefined,
    entry_count: usize = 0,
    group_available: bool = true,
    changed: Emitter(void),
    groups_changed: Emitter(void),
    resources_changed: Emitter(void),
    history_provider: history.ISCMHistoryProvider = undefined,
    history_provider_observable: *observableModule.ObservableValue(?*history.ISCMHistoryProvider, void) = undefined,
    calls: usize = 0,

    fn init(self: *TestProvider) !void {
        self.* = .{
            .changed = Emitter(void).init(testing.allocator),
            .groups_changed = Emitter(void).init(testing.allocator),
            .resources_changed = Emitter(void).init(testing.allocator),
        };
        self.history_provider_observable = try observableModule.observableValue(?*history.ISCMHistoryProvider, void, testing.allocator, "test.historyProvider", null, null);
        self.provider = .{
            .context = self,
            .id = "scm0",
            .provider_id = "scm0",
            .label = "Git",
            .name = "Git",
            .root_path = root,
            .history_provider = self.history_provider_observable.observable(),
            .groups_fn = getGroups,
            .on_did_change = &self.changed,
            .on_did_change_resource_groups = &self.groups_changed,
            .on_did_change_resources = &self.resources_changed,
        };
        self.group = .{
            .context = self,
            .id = "changes",
            .provider = &self.provider,
            .label = "Changes",
            .resources_fn = getResources,
            .on_did_change = &self.changed,
            .on_did_change_resources = &self.resources_changed,
        };
        self.groups = .{&self.group};
        self.history_provider = .{
            .context = self,
            .provide_history_item_refs_fn = provideRefs,
            .provide_history_items_fn = provideItems,
            .provide_history_item_changes_fn = provideChanges,
            .resolve_history_item_refs_common_ancestor_fn = provideAncestor,
        };
    }
    fn deinit(self: *TestProvider) void {
        self.changed.deinit();
        self.groups_changed.deinit();
        self.resources_changed.deinit();
        self.history_provider_observable.destroy();
    }
    fn getGroups(context: *anyopaque) []const *scm.ISCMResourceGroup {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        return if (self.group_available) &self.groups else &.{};
    }
    fn getResources(context: *anyopaque) []const scm.ISCMResource {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        return self.entries[0..self.entry_count];
    }
    fn provideRefs(_: *anyopaque, _: Allocator, _: ?[]const []const u8) ![]history.ISCMHistoryItemRef {
        return error.UnexpectedCall;
    }
    fn provideItems(_: *anyopaque, _: Allocator, _: history.ISCMHistoryOptions) ![]history.ISCMHistoryItem {
        return error.UnexpectedCall;
    }
    fn provideAncestor(_: *anyopaque, _: Allocator, _: []const []const u8) !?[]u8 {
        return error.UnexpectedCall;
    }
    fn provideChanges(context: *anyopaque, a: Allocator, id: []const u8, parent: ?[]const u8) ![]history.ISCMHistoryItemChange {
        const self: *TestProvider = @ptrCast(@alignCast(context));
        self.calls += 1;
        try testing.expectEqualStrings("commit", id);
        try testing.expectEqualStrings("parent", parent.?);
        const result = try a.alloc(history.ISCMHistoryItemChange, 1);
        result[0] = .{ .path = try a.dupe(u8, "modified.ts"), .original_uri = try a.dupe(u8, "file:///original.ts"), .modified_uri = try a.dupe(u8, "file:///modified.ts") };
        return result;
    }
};

fn countEvent(_: void, count: *usize) !void {
    count.* += 1;
}

test "ScmMultiDiffSourceResolver: sorts resources by path and follows live group changes after progress" {
    const a = testing.allocator;
    var svc = SCMService.init(a);
    defer svc.deinit();
    var activities = activity.ActivityService.init(a);
    defer activities.deinit();
    var provider: TestProvider = undefined;
    try provider.init();
    defer provider.deinit();
    provider.group_available = false;
    var resolver = resolvers.ScmMultiDiffSourceResolver{ .allocator = a, .scm_service = svc.interface(), .activity_service = &activities };
    var sources = SourceService.init(a);
    defer sources.deinit();
    const registration = try sources.registerResolver(resolver.interface());
    defer registration.dispose();
    var root_uri = try URI.file(a, root);
    defer root_uri.deinit();
    const root_string = try root_uri.toStringEncoded(a);
    defer a.free(root_string);
    const uri = try resolvers.ScmMultiDiffSourceResolver.getMultiDiffSourceUri(a, root_string, "changes");
    defer a.free(uri);
    const source = (try sources.resolve(try std.Uri.parse(uri))).?;
    defer source.dispose(source.context);
    try testing.expect(!source.isReady());
    var count: usize = 0;
    const listener = try source.on_did_change_resources.listenDisposable(&count, countEvent);
    defer listener.dispose();
    try activities.showViewContainerActivity(scm.VIEWLET_ID, .{ .id = "scan", .badge = .{ .description = "Scanning", .is_progress = true } });
    const repository = try svc.interface().registerSCMProvider(&provider.provider);
    try testing.expect(!source.isReady());
    provider.group_available = true;
    try provider.groups_changed.fire({});
    const names = [_][]const u8{ "githubServer.ts", "env.ts", "githubUri.ts" };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (names, 0..) |name, i| {
        const path = try std.fs.path.join(arena.allocator(), &.{ root, name });
        var file = try URI.file(arena.allocator(), path);
        defer file.deinit();
        provider.entries[i] = .{ .context = &provider, .resource_group = &provider.group, .source_path = path, .multi_diff_modified_uri = try file.toStringEncoded(arena.allocator()) };
    }
    provider.entry_count = 3;
    try provider.resources_changed.fire({});
    try testing.expect(!source.isReady());
    activities.removeActivity(scm.VIEWLET_ID, "scan");
    try testing.expect(source.isReady());
    try testing.expectEqual(@as(usize, 1), count);
    const items = source.resources(source.context);
    try testing.expectEqual(@as(usize, 3), items.len);
    const expected = [_][]const u8{ "env.ts", "githubServer.ts", "githubUri.ts" };
    for (items, expected) |item, name| {
        try testing.expectEqualStrings(name, std.fs.path.basename(try std_uri.fsPath(item.goToFileUri.?, arena.allocator())));
    }
    try testing.expectEqualStrings("changes", source.get_context_keys.?(source.context).scmResourceGroup.?);
    try testing.expectEqualStrings("scm0", source.get_context_keys.?(source.context).scmProvider.?);
    provider.entry_count = 1;
    try provider.resources_changed.fire({});
    try testing.expectEqual(@as(usize, 1), source.resources(source.context).len);
    repository.dispose();
    try testing.expectEqual(@as(usize, 0), source.resources(source.context).len);
    try testing.expectEqual(@as(usize, 0), provider.resources_changed.listenerCount());
    try testing.expectEqual(@as(usize, 3), count);
}

test "ScmHistoryItemResolver: waits for the repository to be added and the history provider" {
    const a = testing.allocator;
    var svc = SCMService.init(a);
    defer svc.deinit();
    var provider: TestProvider = undefined;
    try provider.init();
    defer provider.deinit();
    var resolver = resolvers.ScmHistoryItemResolver{ .allocator = a, .scm_service = svc.interface() };
    var sources = SourceService.init(a);
    defer sources.deinit();
    const registration = try sources.registerResolver(resolver.interface());
    defer registration.dispose();
    const uri = try resolvers.ScmHistoryItemResolver.getMultiDiffSourceUri(a, root, .{ .repositoryId = "scm0", .historyItemId = "commit", .historyItemParentId = "parent", .historyItemDisplayId = "display" });
    defer a.free(uri);
    const source = (try sources.resolve(try std.Uri.parse(uri))).?;
    defer source.dispose(source.context);
    try testing.expect(!source.isReady());
    var count: usize = 0;
    const listener = try source.on_did_change_resources.listenDisposable(&count, countEvent);
    defer listener.dispose();
    const repository = try svc.interface().registerSCMProvider(&provider.provider);
    try testing.expect(!source.isReady());
    provider.history_provider_observable.set(&provider.history_provider, null, null);
    try provider.changed.fire({});
    try testing.expect(source.isReady());
    try testing.expect(source.failure() == null);
    try testing.expectEqual(@as(usize, 1), provider.calls);
    try testing.expectEqual(@as(usize, 1), count);
    const items = source.resources(source.context);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("/original.ts", items[0].originalUri.?.path.percent_encoded);
    try testing.expectEqualStrings("/modified.ts", items[0].modifiedUri.?.path.percent_encoded);
    try testing.expectEqualStrings("/modified.ts", items[0].goToFileUri.?.path.percent_encoded);
    try testing.expectEqualStrings("modified.ts (display)", items[0].goToFileEditorTitle.?);
    try provider.changed.fire({});
    repository.dispose();
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqual(@as(usize, 1), source.resources(source.context).len);
}

const multi_diff_editor_mod = @import("../../browser/multiDiffEditor.zig");
const expectLine = window_fixture.expectLine;
const Io = std.Io;
const editor_factory = @import("../../../../common/editor/editorFactory.zig");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Host: type, comptime createView: anytype, comptime native: type, comptime git_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Host.TerminalWorkbench, createView);
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const runGitTest = git_fixture.runGitTest;
    return struct {
        test "Workbench: serialize and restore multiple diff resources after the SCM provider activates" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const input_mod = @import("../../browser/multiDiffEditorInput.zig");
            const Selection = @import("../../../../../editor/common/core/selection.zig").Selection;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &root_buffer);
            const workspace_root = root_buffer[0..root_len];
            if (!try runGitTest(allocator, workspace_root, &.{"init"})) return error.SkipZigTest;
            try std.testing.expect(try runGitTest(allocator, workspace_root, &.{ "config", "core.autocrlf", "false" }));
            _ = try runGitTest(allocator, workspace_root, &.{ "config", "user.name", "Test User" });
            _ = try runGitTest(allocator, workspace_root, &.{ "config", "user.email", "test@example.com" });
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "old A\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "old B\n" });
            try std.testing.expect(try runGitTest(allocator, workspace_root, &.{ "add", "-A" }));
            try std.testing.expect(try runGitTest(allocator, workspace_root, &.{ "-c", "commit.gpgsign=false", "commit", "-m", "initial" }));
            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "new A\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "new B\n" });

            var registry = editor_factory.EditorFactoryRegistry.init(allocator);
            defer registry.deinit();
            var serializer = input_mod.MultiDiffEditorSerializer.init(allocator);
            try registry.registerEditorSerializer(input_mod.ID, serializer.interface());
            const settings_path = try std.fs.path.join(allocator, &.{ workspace_root, ".git", "test-settings.json" });
            defer allocator.free(settings_path);
            const session_path = try std.fs.path.join(allocator, &.{ workspace_root, ".git", "multi-session.json" });
            defer allocator.free(session_path);
            const desired_selection = Selection.init(1, 2, 1, 4);
            {
                const window = try TestWindow.init(allocator, io, &.{}, 120, 25);
                defer window.deinit();
                const wb = window.workbench;
                try wb.setUserSettingsPaths(&.{settings_path});
                try wb.initSidebar(workspace_root);
                pumpSidebarForTests(wb);
                try git_fixture.init(wb);
                try wb.commands.execute("git.viewChanges");
                for (0..6000) |_| {
                    if (wb.activeTab()) |tab| if (multi_diff_editor_mod.fromTab(tab)) |multi| {
                        if (!multi.widget.getViewModel().?.isLoading()) break;
                    };
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
                }
                const multi = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
                const vm = multi.widget.getViewModel().?;
                try std.testing.expectEqual(@as(usize, 2), vm.items().len);
                try vm.items()[0].setCollapsed(true);
                const expected_doc = vm.items()[1].documentDiffItem;
                try multi.widget.reveal(.{ .original = expected_doc.original.?.uri, .modified = expected_doc.modified.?.uri }, null);
                const control = multi.widget.activeControl() orelse return error.TestExpectedMultiDiffControl;
                try control.modified_editor.setSelections(&.{desired_selection});
                var state = try wb.part.createState(allocator, &registry);
                defer state.deinit(allocator);
                try std.testing.expectEqual(@as(usize, 1), state.groups[0].editors.len);
                try std.testing.expectEqual(@as(usize, 1), state.editor_view_states.len);
                const session = @import("../../../../browser/parts/editor/editorSession.zig");
                try session.savePart(allocator, io, session_path, &state);
            }
            // Source metadata is restored but not resolved until the real extension
            // registers its repository. The working text must come from current disk.
            try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "restored new B\n" });
            const session = @import("../../../../browser/parts/editor/editorSession.zig");
            var loaded = (try session.loadPart(allocator, io, session_path)).?;
            defer loaded.deinit(allocator);
            const restored = try TestWindow.initWithOptions(allocator, io, &.{}, 120, 25, .{}, .{ .data = loaded, .registry = &registry });
            defer restored.deinit();
            const wb = restored.workbench;
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            const tab = wb.activeTab() orelse return error.TestExpectedMultiDiffTab;
            const multi = multi_diff_editor_mod.fromTab(tab) orelse return error.TestExpectedMultiDiffTab;
            try std.testing.expect(multi.widget.getViewModel().?.isLoading());
            try std.testing.expect(multi.input.source_binding != null);
            try wb.setUserSettingsPaths(&.{settings_path});
            try wb.initSidebar(workspace_root);
            pumpSidebarForTests(wb);
            try git_fixture.init(wb);
            for (0..6000) |_| {
                if (!multi.widget.getViewModel().?.isLoading()) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const vm = multi.widget.getViewModel().?;
            try std.testing.expect(!vm.isLoading());
            try std.testing.expectEqual(@as(usize, 2), vm.items().len);
            try std.testing.expect(vm.items()[0].collapsed());
            try std.testing.expectEqual(vm.items()[1], vm.activeDiffItem().?);
            try expectLine(vm.items()[1].modified.model, 1, "restored new B");
            const control = multi.widget.activeControl() orelse return error.TestExpectedMultiDiffControl;
            const selections = try control.modified_editor.getSelections();
            defer allocator.free(selections);
            try std.testing.expectEqualSlices(Selection, &.{desired_selection}, selections);
        }
    };
}
