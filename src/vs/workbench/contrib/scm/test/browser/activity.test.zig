// Port of `src/vs/workbench/contrib/scm/test/browser/activity.test.ts`.
const std = @import("std");
const testing = std.testing;

const scm = @import("../../common/scm.zig");
const history = @import("../../common/history.zig");
const SCMService = @import("../../common/scmService.zig").SCMService;
const contextkey = @import("../../../../../platform/contextkey/common/contextkey.zig");
const ActivityService = @import("../../../../services/activity/browser/activityService.zig").ActivityService;
const statusbar = @import("../../../../browser/parts/statusbar/statusbarPart.zig");
const activity = @import("../../browser/activity.zig");
const event = @import("../../../../../base/common/event.zig");
const observableModule = @import("../../../../../base/common/observableInternal/observables/observableValue.zig");

const TestProvider = struct {
    base: scm.ISCMProvider = undefined,
    groups_changed: event.Emitter(void),
    resources_changed: event.Emitter(void),
    count_observable: *observableModule.ObservableValue(?usize, void),
    name_observable: *observableModule.ObservableValue(?[]const u8, void),
    context_observable: *observableModule.ObservableValue(?[]const u8, void),
    commands_observable: *observableModule.ObservableValue([]const scm.Command, void),
    history_observable: *observableModule.ObservableValue(?*history.ISCMHistoryProvider, void),

    fn init(self: *TestProvider) !void {
        self.groups_changed = .init(testing.allocator);
        self.resources_changed = .init(testing.allocator);
        self.count_observable = try observableModule.observableValue(?usize, void, testing.allocator, "test.count", null, null);
        self.name_observable = try observableModule.observableValue(?[]const u8, void, testing.allocator, "test.name", null, null);
        self.context_observable = try observableModule.observableValue(?[]const u8, void, testing.allocator, "test.context", null, null);
        self.commands_observable = try observableModule.observableValue([]const scm.Command, void, testing.allocator, "test.commands", &.{}, null);
        self.history_observable = try observableModule.observableValue(?*history.ISCMHistoryProvider, void, testing.allocator, "test.history", null, null);
        self.base = .{
            .context = self,
            .id = "git",
            .provider_id = "git",
            .label = "Git",
            .name = "worktree",
            .count = self.count_observable.observable(),
            .active_repository_name = self.name_observable.observable(),
            .context_value = self.context_observable.observable(),
            .status_bar_commands = self.commands_observable.observable(),
            .history_provider = self.history_observable.observable(),
            .groups_fn = groups,
            .on_did_change_resource_groups = &self.groups_changed,
            .on_did_change_resources = &self.resources_changed,
        };
    }

    fn deinit(self: *TestProvider) void {
        self.history_observable.destroy();
        self.commands_observable.destroy();
        self.context_observable.destroy();
        self.name_observable.destroy();
        self.count_observable.destroy();
        self.groups_changed.deinit();
        self.resources_changed.deinit();
    }

    fn groups(_: *anyopaque) []const *scm.ISCMResourceGroup {
        return &.{};
    }
};

const TestView = struct {
    active: *observableModule.ObservableValue(?scm.ActiveRepository, void),
    focused: *observableModule.ObservableValue(?*scm.ISCMRepository, void),
    changed: event.Emitter(?scm.ActiveRepository),
    focus_changed: event.Emitter(?*scm.ISCMRepository),
    fn focusedFn(context: *anyopaque) ?*scm.ISCMRepository {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.focused.get();
    }
    fn focusFn(_: *anyopaque, _: *scm.ISCMRepository) void {}
    fn pinFn(_: *anyopaque, _: ?*scm.ISCMRepository) void {}
    fn interface(self: *@This()) scm.ISCMViewService {
        return .{
            .context = self,
            .active_repository = self.active.observable(),
            .focused_repository_fn = focusedFn,
            .focus_fn = focusFn,
            .pin_active_repository_fn = pinFn,
            .on_did_change_active_repository = &self.changed,
            .on_did_focus_repository = &self.focus_changed,
        };
    }
};

test "SCMActiveRepositoryController: uses and clears the active repository name override" {
    const allocator = testing.allocator;
    var provider: TestProvider = undefined;
    try provider.init();
    defer provider.deinit();

    var service = SCMService.init(allocator);
    defer service.deinit();
    const repository = try service.registerSCMProvider(&provider.base);
    defer repository.dispose();

    var active = try observableModule.observableValue(?scm.ActiveRepository, void, allocator, "test.active", .{ .repository = &repository.iface, .pinned = false }, null);
    defer active.destroy();
    var focused = try observableModule.observableValue(?*scm.ISCMRepository, void, allocator, "test.focused", &repository.iface, null);
    defer focused.destroy();

    var view = TestView{
        .active = active,
        .focused = focused,
        .changed = .init(allocator),
        .focus_changed = .init(allocator),
    };
    defer view.changed.deinit();
    defer view.focus_changed.deinit();

    var activity_service = ActivityService.init(allocator);
    defer activity_service.deinit();
    var statusbar_service = try statusbar.StatusbarService.init(allocator);
    defer statusbar_service.deinit();

    var keys = contextkey.ContextKeyService.init(allocator);
    defer keys.deinit();
    var resource_events = event.Emitter(void).init(allocator);
    defer resource_events.deinit();

    const controller = try activity.SCMActiveRepositoryController.create(
        allocator,
        service.interface(),
        view.interface(),
        &resource_events,
        &activity_service,
        &statusbar_service,
        null,
        keys.interface(),
    );
    defer controller.destroy();

    const names = [_]?[]const u8{
        keys.getValue("scmActiveRepositoryName").string,
    };
    _ = names;

    try testing.expectEqualStrings("worktree", keys.getValue("scmActiveRepositoryName").string);

    provider.name_observable.set("repository", null, null);
    try testing.expectEqualStrings("repository", keys.getValue("scmActiveRepositoryName").string);

    provider.name_observable.set(null, null, null);
    try testing.expectEqualStrings("worktree", keys.getValue("scmActiveRepositoryName").string);
}

test "SCMActiveRepositoryController: status labels survive repeated Git status publications" {
    const allocator = testing.allocator;
    var provider: TestProvider = undefined;
    try provider.init();
    defer provider.deinit();

    var service = SCMService.init(allocator);
    defer service.deinit();
    const repository = try service.registerSCMProvider(&provider.base);
    defer repository.dispose();
    const active = try observableModule.observableValue(?scm.ActiveRepository, void, allocator, "test.active", .{ .repository = &repository.iface, .pinned = false }, null);
    defer active.destroy();
    const focused = try observableModule.observableValue(?*scm.ISCMRepository, void, allocator, "test.focused", &repository.iface, null);
    defer focused.destroy();
    var view = TestView{
        .active = active,
        .focused = focused,
        .changed = .init(allocator),
        .focus_changed = .init(allocator),
    };
    defer view.changed.deinit();
    defer view.focus_changed.deinit();
    var activity_service = ActivityService.init(allocator);
    defer activity_service.deinit();
    var statusbar_service = try statusbar.StatusbarService.init(allocator);
    defer statusbar_service.deinit();
    var resource_events = event.Emitter(void).init(allocator);
    defer resource_events.deinit();
    const controller = try activity.SCMActiveRepositoryController.create(allocator, service.interface(), view.interface(), &resource_events, &activity_service, &statusbar_service, null, null);
    defer controller.destroy();

    // Git publishes a fresh command list on each status refresh, alternating
    // between two arenas. Identical contents do not extend the old lifetime.
    var first_title = "$(sync)".*;
    var second_title = "$(sync)".*;
    const checkout: scm.Command = .{ .id = "git.checkout", .title = "$(git-branch) main", .tooltip = "main, Checkout Branch/Tag..." };
    const first = [_]scm.Command{ checkout, .{ .id = "git.sync", .title = &first_title, .tooltip = "Synchronize Changes" } };
    const second = [_]scm.Command{ checkout, .{ .id = "git.sync", .title = &second_title, .tooltip = "Synchronize Changes" } };
    provider.commands_observable.set(&first, null, null);
    provider.commands_observable.set(&second, null, null);

    // Simulate the next Git refresh reusing the first arena for other text,
    // before it publishes the newly computed commands.
    @memcpy(&first_title, "Changes");
    const sync = statusbar_service.model().findEntry("status.scm.1") orelse return error.TestExpectedStatusEntry;
    try testing.expectEqualStrings("$(sync)", sync.item.text());
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("↻", try sync.item.renderLabelText(arena.allocator(), sync.item.text()));

    const changed = [_]scm.Command{ checkout, .{ .id = "git.sync", .title = "$(sync) 1↓ 2↑", .tooltip = "Pull 1 and push 2 commits" } };
    provider.commands_observable.set(&changed, null, null);
    try testing.expectEqualStrings("$(sync) 1↓ 2↑", statusbar_service.model().findEntry("status.scm.1").?.item.text());
}
