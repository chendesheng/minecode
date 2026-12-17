// Port of `src/vs/editor/contrib/codeAction/test/browser/codeAction.test.ts`.
const ITextModel = @import("../../../../common/model.zig").ITextModel;
const std = @import("std");
const a = std.testing.allocator;
const languages = @import("../../../../common/languages.zig");
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const TestModel = @import("../../../../test/common/port/testSupport.zig").TestModel;
const Range = @import("../../../../common/core/range.zig").Range;
const Registry = @import("../../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(languages.CodeActionProvider);
const Kind = @import("../../../../../base/common/hierarchicalKind.zig").HierarchicalKind;
const cancellation = @import("../../../../../base/common/cancellation.zig");
const Disposable = cancellation.IDisposable;
const types = @import("../../common/types.zig");
const codeAction = @import("../../browser/codeAction.zig");

const Provider = struct {
    actions: []const languages.CodeAction = &.{},
    kinds: ?[]const []const u8 = null,
    forward: bool = false,
    invoked: bool = false,
    asynchronous: bool = false,
    callback: ?languages.CodeActionCallback = null,
    token: cancellation.CancellationToken = .None,
    canceled: bool = false,
    releases: usize = 0,
    resolve_enabled: bool = false,
    resolved: usize = 0,

    fn interface(self: *Provider) languages.CodeActionProvider {
        return .{ .context = self, .provided_kinds = self.kinds, .provide_code_actions = provide, .request_code_actions = if (self.asynchronous) request else null, .resolve_code_action = if (self.resolve_enabled) resolveAction else null };
    }
    fn provide(context: *anyopaque, allocator: std.mem.Allocator, _: ITextModel, _: Range, call: languages.CodeActionContext, _: cancellation.CancellationToken) !languages.CodeActionList {
        const self: *Provider = @ptrCast(@alignCast(context));
        self.invoked = true;
        if (self.forward) {
            const actions = try allocator.alloc(languages.CodeAction, 1);
            actions[0] = .{ .title = call.only orelse "", .kind = call.only };
            return .{ .actions = actions };
        }
        return .{ .actions = self.actions, .disposable = Disposable.from(Provider, self, release) };
    }
    fn request(context: *anyopaque, _: std.mem.Allocator, _: ITextModel, _: Range, _: languages.CodeActionContext, token: cancellation.CancellationToken, callback: languages.CodeActionCallback) !?Disposable {
        const self: *Provider = @ptrCast(@alignCast(context));
        self.invoked = true;
        self.token = token;
        self.callback = callback;
        return Disposable.from(Provider, self, cancel);
    }
    fn resolveAction(context: *anyopaque, _: std.mem.Allocator, action: languages.CodeAction, _: cancellation.CancellationToken) !?languages.CodeAction {
        const self: *Provider = @ptrCast(@alignCast(context));
        self.resolved += 1;
        var resolved = action;
        resolved.title = "Provider must not replace this title";
        resolved.edit = .{};
        return resolved;
    }
    fn cancel(self: *Provider) void {
        self.canceled = self.token.isCancellationRequested();
        self.callback = null;
    }
    fn release(self: *Provider) void {
        self.releases += 1;
    }
    fn resolve(self: *Provider) void {
        const callback = self.callback orelse return;
        self.callback = null;
        callback.complete(callback.context, .{ .actions = self.actions, .disposable = Disposable.from(Provider, self, release) });
    }
};

const Receiver = struct {
    result: ?*codeAction.ManagedCodeActionSet = null,
    failure: ?anyerror = null,
    fn ready(context: *anyopaque, value: anyerror!*codeAction.ManagedCodeActionSet) void {
        const self: *Receiver = @ptrCast(@alignCast(context));
        if (value) |result| self.result = result else |err| self.failure = err;
    }
    fn listener(self: *Receiver) codeAction.Listener {
        return .{ .context = self, .complete = ready };
    }
};

fn collect(registry: *Registry, model: *TextModel, filter: types.CodeActionFilter) !*codeAction.ManagedCodeActionSet {
    var receiver: Receiver = .{};
    const pending = try codeAction.getCodeActions(a, registry, model, Range.init(1, 1, 2, 1), .{ .type = .Auto, .trigger_action = .Default, .filter = filter }, .None, receiver.listener());
    try std.testing.expect(pending == null);
    return receiver.result orelse return receiver.failure orelse error.ExpectedActionSet;
}

fn expectTitles(result: *codeAction.ManagedCodeActionSet, titles: []const []const u8) !void {
    defer result.dispose();
    try std.testing.expectEqual(titles.len, result.valid_actions.len);
    for (titles, result.valid_actions) |expected, item| try std.testing.expectEqualStrings(expected, item.action.title);
}

test "CodeActions are sorted by type, #38623" {
    var model = try TestModel.init(a, "test1\ntest2\ntest3", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    const marker = @import("../../../../../platform/markers/common/markers.zig").MarkerData{ .message = "abc" };
    var provider = Provider{ .actions = &.{
        .{ .title = "Extract to inner function in function \"test\"", .command = .{ .id = "1" } },
        .{ .title = "aTitle", .diagnostics = &.{marker} },
        .{ .title = "abc", .edit_json = .{ .null = {} } },
        .{ .title = "bcd", .command = .{ .id = "_internal_command_delegation" } },
        .{ .title = "abc", .command = .{ .id = "_internal_command_delegation" } },
        .{ .title = "bTitle", .diagnostics = &.{marker} },
    } };
    const registration = try registry.register(.{ .language = "fooLang" }, provider.interface());
    defer registration.dispose();
    try expectTitles(try collect(&registry, model.model, .{}), &.{ "aTitle", "bTitle", "Extract to inner function in function \"test\"", "abc", "bcd", "abc" });
    try std.testing.expectEqual(1, provider.releases);
}

test "getCodeActions should filter by scope" {
    var model = try TestModel.init(a, "test1\ntest2\ntest3", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var provider = Provider{ .actions = &.{ .{ .title = "a", .kind = "a" }, .{ .title = "b", .kind = "b" }, .{ .title = "a.b", .kind = "a.b" } } };
    const registration = try registry.register(.{ .language = "fooLang" }, provider.interface());
    defer registration.dispose();
    try expectTitles(try collect(&registry, model.model, .{ .include = .init("a") }), &.{ "a", "a.b" });
    try expectTitles(try collect(&registry, model.model, .{ .include = .init("a.b") }), &.{"a.b"});
    try expectTitles(try collect(&registry, model.model, .{ .include = .init("a.b.c") }), &.{});
}

test "getCodeActions should forward requested scope to providers" {
    var model = try TestModel.init(a, "test1\ntest2", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var provider = Provider{ .forward = true };
    const registration = try registry.register(.{ .language = "fooLang" }, provider.interface());
    defer registration.dispose();
    try expectTitles(try collect(&registry, model.model, .{ .include = .init("a") }), &.{"a"});
}

test "getCodeActions should not return source code action by default" {
    var model = try TestModel.init(a, "test1\ntest2", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var provider = Provider{ .actions = &.{ .{ .title = "a", .kind = "source" }, .{ .title = "b", .kind = "b" } } };
    const registration = try registry.register(.{ .language = "fooLang" }, provider.interface());
    defer registration.dispose();
    try expectTitles(try collect(&registry, model.model, .{}), &.{"b"});
    try expectTitles(try collect(&registry, model.model, .{ .include = types.CodeActionKind.Source, .include_source_actions = true }), &.{"a"});
}

test "getCodeActions should support filtering out some requested source code actions #84602" {
    var model = try TestModel.init(a, "test1\ntest2", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var provider = Provider{ .actions = &.{ .{ .title = "a", .kind = "source" }, .{ .title = "b", .kind = "source.test" }, .{ .title = "c", .kind = "c" } } };
    const registration = try registry.register(.{ .language = "fooLang" }, provider.interface());
    defer registration.dispose();
    try expectTitles(try collect(&registry, model.model, .{ .include = .init("source.test"), .excludes = &.{types.CodeActionKind.Source}, .include_source_actions = true }), &.{"b"});
}

test "getCodeActions no invoke a provider that has been excluded #84602" {
    var model = try TestModel.init(a, "test1\ntest2", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var first = Provider{ .actions = &.{.{ .title = "a", .kind = "refactor" }} };
    var excluded = Provider{ .actions = &.{.{ .title = "x", .kind = "refactor.sub" }}, .kinds = &.{"refactor.sub"} };
    const one = try registry.register(.{ .language = "fooLang" }, first.interface());
    defer one.dispose();
    const two = try registry.register(.{ .language = "fooLang" }, excluded.interface());
    defer two.dispose();
    try expectTitles(try collect(&registry, model.model, .{ .include = types.CodeActionKind.Refactor, .excludes = &.{Kind.init("refactor.sub")} }), &.{"a"});
    try std.testing.expect(!excluded.invoked);
}

test "getCodeActions should not invoke code action providers filtered out by providedCodeActionKinds" {
    var model = try TestModel.init(a, "test1\ntest2", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var provider = Provider{ .kinds = &.{"refactor"} };
    const registration = try registry.register(.{ .language = "fooLang" }, provider.interface());
    defer registration.dispose();
    try expectTitles(try collect(&registry, model.model, .{ .include = types.CodeActionKind.QuickFix }), &.{});
    try std.testing.expect(!provider.invoked);
}

test "getCodeActions: concurrent provider ordering and cancellation release cached results" {
    var model = try TestModel.init(a, "test1\ntest2", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var low = Provider{ .asynchronous = true, .actions = &.{.{ .title = "low" }} };
    var high = Provider{ .asynchronous = true, .actions = &.{.{ .title = "high" }} };
    const one = try registry.register(.{ .language = "*" }, low.interface());
    defer one.dispose();
    const two = try registry.register(.{ .language = "fooLang" }, high.interface());
    defer two.dispose();
    var receiver: Receiver = .{};
    var source = try cancellation.CancellationTokenSource.init(a);
    defer source.deinit();
    const trigger: types.CodeActionTrigger = .{ .type = .Invoke, .trigger_action = .Default };
    const token = try source.token();
    const first = try codeAction.getCodeActions(a, &registry, model.model, Range.init(1, 1, 2, 1), trigger, token, receiver.listener());
    try std.testing.expect(first != null and low.invoked and high.invoked);
    low.resolve();
    try std.testing.expect(receiver.result == null);
    high.resolve();
    try expectTitles(receiver.result.?, &.{ "high", "low" });
    receiver = .{};
    const second = try codeAction.getCodeActions(a, &registry, model.model, Range.init(1, 1, 2, 1), trigger, token, receiver.listener());
    try std.testing.expect(second != null);
    low.resolve();
    source.cancel();
    try std.testing.expect(receiver.failure.? == error.CancellationError);
    try std.testing.expect(high.canceled and high.callback == null);
    try std.testing.expectEqual(2, low.releases);
    try std.testing.expectEqual(1, high.releases);
}

test "executeCodeActionProvider: resolves only valid requested items and retains source actions" {
    var model = try TestModel.init(a, "example", "fooLang");
    defer model.deinit();
    var registry = Registry.init(a);
    defer registry.deinit();
    var provider = Provider{ .resolve_enabled = true, .actions = &.{
        .{ .title = "first", .kind = "quickfix", .is_preferred = true },
        .{ .title = "disabled", .kind = "quickfix", .disabled = "not available" },
        .{ .title = "source", .kind = "source.organizeImports" },
    } };
    const registration = try registry.register(.{ .language = "fooLang" }, provider.interface());
    defer registration.dispose();
    var receiver: Receiver = .{};
    var pending: ?Disposable = null;
    const args: codeAction.ExecuteCodeActionProviderArgs = .{ .allocator = a, .registry = &registry, .model = model.model, .range = .init(1, 1, 1, 2), .kind = null, .resolve_count = 1, .listener = .{ .context = &receiver, .complete = Receiver.ready }, .pending = &pending };
    try std.testing.expect((try codeAction.executeCodeActionProvider(&args)) == null);
    const result = receiver.result orelse return receiver.failure orelse error.ExpectedActionSet;
    defer result.dispose();
    try std.testing.expectEqual(@as(usize, 2), result.valid_actions.len);
    try std.testing.expectEqualStrings("first", result.valid_actions[0].action.title);
    try std.testing.expect(result.valid_actions[0].action.edit != null);
    try std.testing.expectEqualStrings("source", result.valid_actions[1].action.title);
    try std.testing.expect(result.valid_actions[1].action.edit == null);
    try std.testing.expectEqual(@as(usize, 1), provider.resolved);
}

const Allocator = std.mem.Allocator;
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const seedFile = window_fixture.seedFile;
    return struct {
        test "Diff editor commands: Quick Fix queries the focused real model and executes the selected action" {
            const io = std.testing.io;

            const Controller = @import("../../browser/codeActionController.zig").CodeActionController;
            const MountedProvider = struct {
                last_invoked: ?ITextModel = null,
                runs: usize = 0,
                const kinds: []const []const u8 = &.{ "quickfix", "refactor" };
                fn provide(context: *anyopaque, arena: Allocator, model: ITextModel, _: Range, action_context: languages.CodeActionContext, _: CancellationToken) !languages.CodeActionList {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (action_context.trigger_kind == 1) self.last_invoked = model;
                    const ranges = try arena.dupe(Range, &.{Range.init(1, 1, 1, 3)});
                    return .{ .actions = try arena.dupe(languages.CodeAction, &.{ .{ .title = "Fix selection", .kind = "quickfix", .is_preferred = true, .ranges = ranges, .command = .{ .id = "test.runCodeAction", .title = "Fix selection" } }, .{ .title = "Refactor selection", .kind = "refactor", .command = .{ .id = "test.runCodeAction", .title = "Refactor selection" } } }) };
                }
                fn run(context: *anyopaque) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.runs += 1;
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "actions.txt", "old");
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{}, 100, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "old", "new", "Original", "Modified");
            const tab = wb.activeTab().?;
            const widget = tab.diff.?.widget;
            var options = widget.currentOptions();
            options.original_editable = true;
            options.read_only = false;
            _ = try widget.updateOptions(options);
            var provider: MountedProvider = .{};
            try wb.commands.registerCommand(.{ .id = "test.runCodeAction", .context = &provider, .run = MountedProvider.run }, .{ .id = "test.runCodeAction", .title = "Run quick fix" }, .{ .show_in_palette = false });
            defer wb.commands.unregister("test.runCodeAction");
            const registration = try wb.language_extensions.features.?.code_action_provider.register(.{ .language = "*" }, .{ .context = &provider, .provide_code_actions = MountedProvider.provide, .provided_kinds = MountedProvider.kinds });
            defer registration.dispose();
            try std.testing.expect(widget.modified_editor.has_code_action_provider);
            try std.testing.expect(widget.original_editor.has_code_action_provider);
            for (0..24) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
            try std.testing.expect(widget.original_editor.getInstantiatedContribution(Controller) != null);
            try std.testing.expect(widget.modified_editor.getInstantiatedContribution(Controller) != null);
            try wb.commands.execute("editor.action.quickFix");
            for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
            try std.testing.expect(provider.last_invoked.?.eql(widget.modified_editor.model.interface()));
            const menu = wb.context_menu_service.current orelse return error.MissingCodeActionMenu;
            try std.testing.expectEqualStrings("Quick Fix", menu.items.items[0].label);
            try std.testing.expectEqualStrings("Fix selection", menu.items.items[1].label);
            try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .home }));
            const controller = widget.modified_editor.getInstantiatedContribution(Controller).?;
            try std.testing.expect(wb.context_keys.interface().getContextKeyValue("codeActionMenuVisible").boolean);
            try std.testing.expectEqual(@as(usize, 1), controller.highlight_ids.len);
            try std.testing.expectEqual(Range.init(1, 1, 1, 3), widget.modified_editor.model.getDecorationRange(controller.highlight_ids[0]).?);
            try wb.commands.execute("selectNextCodeAction");
            try std.testing.expectEqual(@as(usize, 0), controller.highlight_ids.len);
            try wb.commands.execute("selectPrevCodeAction");
            try std.testing.expectEqual(@as(usize, 1), controller.highlight_ids.len);
            try wb.commands.execute("acceptSelectedCodeAction");
            try std.testing.expectEqual(@as(usize, 1), provider.runs);
            try std.testing.expectEqual(@as(usize, 0), controller.highlight_ids.len);
            try std.testing.expect(!wb.context_keys.interface().getContextKeyValue("codeActionMenuVisible").boolean);
            widget.setFocus(.original);
            try wb.commands.execute("editor.action.quickFix");
            for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
            try std.testing.expect(provider.last_invoked.?.eql(widget.original_editor.model.interface()));
            try std.testing.expect(wb.context_menu_service.handleKey(&.{ .key = .escape }));
            try std.testing.expectEqual(@as(usize, 1), provider.runs);
            // An unavailable scoped action uses the shared model-anchored message,
            // not the terminal status line. The registered Escape action clears it.
            const original_controller = widget.original_editor.getInstantiatedContribution(Controller).?;
            original_controller.manualTriggerAtCurrentPosition("No organize imports action available", .OrganizeImports, .{ .include = @import("../../common/types.zig").CodeActionKind.SourceOrganizeImports, .include_source_actions = true }, .IfSingle);
            for (0..12) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
            const MessageController = @import("../../../message/browser/messageController.zig").MessageController;
            const message = widget.original_editor.getInstantiatedContribution(MessageController) orelse return error.MissingEditorMessage;
            try std.testing.expect(message.isVisible());
            const LightBulb = @import("../../browser/lightBulbWidget.zig").LightBulbWidget;
            const bulb = widget.original_editor.getInstantiatedContribution(LightBulb) orelse return error.MissingLightBulb;
            try std.testing.expectEqual(1, bulb.on_click.listenerCount());
            try std.testing.expect(bulb != widget.modified_editor.getInstantiatedContribution(LightBulb).?);
            const mouse_listeners = widget.original_editor.on_did_mouse_event.listenerCount();
            try std.testing.expectEqualStrings("No organize imports action available", message.message.?);
            try std.testing.expect(wb.context_keys.interface().getContextKeyValue("messageVisible").boolean);
            try wb.commands.execute("leaveEditorMessage");
            try std.testing.expect(!message.isVisible());
            try std.testing.expectEqual(mouse_listeners - 1, widget.original_editor.on_did_mouse_event.listenerCount());
            try message.showMessage("Another message", widget.original_editor.modelCursorPosition());
            try std.testing.expectEqual(mouse_listeners, widget.original_editor.on_did_mouse_event.listenerCount());
            original_controller.unbind();
            try std.testing.expect(message.isVisible());
            try std.testing.expectEqual(0, bulb.on_click.listenerCount());
            try std.testing.expectEqual(bulb, widget.original_editor.getContribution(LightBulb).?);
            try wb.commands.execute("leaveEditorMessage");
            try std.testing.expect(!wb.context_keys.interface().getContextKeyValue("messageVisible").boolean);
        }
    };
}
