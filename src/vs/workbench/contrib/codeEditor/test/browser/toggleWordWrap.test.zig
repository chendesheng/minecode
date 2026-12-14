// Unit tests for `src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.zig`
// and transient model properties in `abstractCodeEditorService.zig`.
const editor_all = @import("../../../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;
const toggle = @import("../../browser/toggleWordWrap.zig");
const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const IDiffEditor = @import("../../../../../editor/browser/editorBrowser.zig").IDiffEditor;
const code_editor_service = @import("../../../../../editor/browser/services/codeEditorService.zig");
const TransientModelPropertyStore = @import("../../../../../editor/browser/services/abstractCodeEditorService.zig").TransientModelPropertyStore;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const actions = @import("../../../../../platform/actions/common/actions.zig");
const contextkey = @import("../../../../../platform/contextkey/common/contextkey.zig");
const event = @import("../../../../../base/common/event.zig");
const editor_service = @import("../../../../services/editor/common/editorService.zig");
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const editor_common = @import("../../../../common/editor.zig");
const ServiceCollection = @import("../../../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection;
const InstantiationService = @import("../../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;

const TestCodeEditorService = struct {
    allocator: std.mem.Allocator,
    store: TransientModelPropertyStore,
    focused: ?*Editor = null,
    active: ?*Editor = null,
    diff_editors: std.ArrayList(IDiffEditor) = .empty,

    fn init(allocator: std.mem.Allocator) TestCodeEditorService {
        return .{
            .allocator = allocator,
            .store = .init(allocator),
        };
    }

    fn deinit(self: *TestCodeEditorService) void {
        self.diff_editors.deinit(self.allocator);
        self.store.deinit();
    }

    fn interface(self: *TestCodeEditorService) code_editor_service.ICodeEditorService {
        return .{
            .context = self,
            .focused = getFocused,
            .active = getActive,
            .list_diff_editors = listDiffEditors,
            .set_transient_model_property = setTransient,
            .get_transient_model_property = getTransient,
            .on_did_change_transient_model_property = &self.store.on_did_change_transient_model_property,
        };
    }

    fn getFocused(context: *anyopaque) ?code_editor_service.ICodeEditor {
        const self: *TestCodeEditorService = @ptrCast(@alignCast(context));
        return if (self.focused) |ed| ed.interface() else null;
    }

    fn getActive(context: *anyopaque) ?code_editor_service.ICodeEditor {
        const self: *TestCodeEditorService = @ptrCast(@alignCast(context));
        return if (self.active) |ed| ed.interface() else null;
    }

    fn listDiffEditors(context: *anyopaque) []const IDiffEditor {
        const self: *TestCodeEditorService = @ptrCast(@alignCast(context));
        return self.diff_editors.items;
    }

    fn setTransient(context: *anyopaque, model: *TextModel, key: []const u8, value: code_editor_service.TransientPropertyValue) !void {
        const self: *TestCodeEditorService = @ptrCast(@alignCast(context));
        try self.store.setTransientModelProperty(model, key, value);
    }

    fn getTransient(context: *anyopaque, model: *const TextModel, key: []const u8) ?code_editor_service.TransientPropertyValue {
        const self: *TestCodeEditorService = @ptrCast(@alignCast(context));
        return self.store.getTransientModelProperty(model, key);
    }
};

const FakeDiffEditor = struct {
    original: *Editor,
    modified: *Editor,
    side_by_side: bool = true,
    refresh_count: usize = 0,
    on_did_change_model: event.Emitter(void),

    fn init(allocator: std.mem.Allocator, original: *Editor, modified: *Editor) FakeDiffEditor {
        original.in_diff_editor = true;
        modified.in_diff_editor = true;
        return .{
            .original = original,
            .modified = modified,
            .on_did_change_model = .init(allocator),
        };
    }

    fn deinit(self: *FakeDiffEditor) void {
        self.on_did_change_model.deinit();
    }

    fn interface(self: *FakeDiffEditor) IDiffEditor {
        return .{
            .context = self,
            .switch_side = noop,
            .exit_compare_move = noop,
            .revert_focused = noop,
            .get_original_editor = getOriginal,
            .delegated_editor = .{ .context = self, .get_target_editor = getModified },
            .collapse_all = noop,
            .show_all = noop,
            .accessible_next = noop,
            .accessible_previous = noop,
            .on_did_change_model = &self.on_did_change_model,
            .render_side_by_side = isSideBySide,
            .refresh_word_wrap = refreshLayout,
        };
    }

    fn noop(_: *anyopaque) !void {}
    fn getOriginal(context: *anyopaque) ?@import("../../../../../editor/browser/editorBrowser.zig").ICodeEditor {
        const self: *FakeDiffEditor = @ptrCast(@alignCast(context));
        return self.original.interface();
    }
    fn getModified(context: *anyopaque) ?@import("../../../../../editor/browser/editorBrowser.zig").ICodeEditor {
        const self: *FakeDiffEditor = @ptrCast(@alignCast(context));
        return self.modified.interface();
    }
    fn isSideBySide(context: *anyopaque) bool {
        const self: *FakeDiffEditor = @ptrCast(@alignCast(context));
        return self.side_by_side;
    }
    fn refreshLayout(context: *anyopaque) !void {
        const self: *FakeDiffEditor = @ptrCast(@alignCast(context));
        self.refresh_count += 1;
    }
};

test "TransientModelPropertyStore: deduplicates writes and cleans up on model disposal" {
    const allocator = testing.allocator;
    const io = testing.io;
    var store = TransientModelPropertyStore.init(allocator);
    defer store.deinit();

    var change_count: usize = 0;
    const Listener = struct {
        fn onChanged(_: *TextModel, count: *usize) !void {
            count.* += 1;
        }
    };
    const sub = try store.on_did_change_transient_model_property.listenDisposable(&change_count, Listener.onChanged);
    defer sub.dispose();

    const editor = try editor_all.createFromText(allocator, io, "hello world", "transient.txt", 30, 5);
    try store.setTransientModelProperty(editor.model, "k", .{ .string = "off" });
    try testing.expectEqual(@as(usize, 1), change_count);
    try testing.expectEqualStrings("off", store.getTransientModelProperty(editor.model, "k").?.string);

    // Identical write does not fire another change event.
    try store.setTransientModelProperty(editor.model, "k", .{ .string = "off" });
    try testing.expectEqual(@as(usize, 1), change_count);

    // Clearing fires and removes the property.
    try store.setTransientModelProperty(editor.model, "k", .none);
    try testing.expectEqual(@as(usize, 2), change_count);
    try testing.expect(store.getTransientModelProperty(editor.model, "k") == null);

    try store.setTransientModelProperty(editor.model, "k", .{ .string = "on" });
    try testing.expectEqual(@as(usize, 1), store.watchers.count());

    // Disposing the model automatically removes its watcher.
    editor.deinit();
    allocator.destroy(editor);
    try testing.expectEqual(@as(usize, 0), store.watchers.count());
}

test "ToggleWordWrap: toggles configured on/off, respects override1 precedence and syncs split editors" {
    const allocator = testing.allocator;
    const io = testing.io;
    var code_editors = TestCodeEditorService.init(allocator);
    defer code_editors.deinit();
    const api = code_editors.interface();

    const long_line = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    const editor = try editor_all.createFromText(allocator, io, long_line, "wrap.txt", 24, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.attachCodeEditorService(api, null);
    if (editor.getContribution(toggle.ToggleWordWrapController) == null) {
        try editor.registerEditorContribution(toggle.ToggleWordWrapController, .eager);
        try testing.expect(editor.getContribution(toggle.ToggleWordWrapController) != null);
    }
    code_editors.active = editor;

    // Default wrap is on -> long line wraps across multiple view lines.
    try testing.expect(editor.viewLineCount() > 1);
    try testing.expect(editor.getWrappingInfo().wrapping_column != -1);

    // First toggle writes transient override 'off' and unwraps to a single view line.
    try toggle.ToggleWordWrapAction.runForEditor(api, editor.interface());
    try testing.expectEqual(toggle.IWordWrapTransientState.Override.off, toggle.readTransientState(editor.model, api).?.word_wrap_override);
    try testing.expectEqual(@as(usize, 1), editor.viewLineCount());
    try testing.expectEqual(@as(f64, -1), editor.getWrappingInfo().wrapping_column);

    // Opening a split editor on the same model immediately inherits the transient toggle.
    const split = try Editor.createViewFromEditor(editor, 24, 6);
    defer {
        split.deinit();
        allocator.destroy(split);
    }
    try split.attachCodeEditorService(api, null);
    if (split.getContribution(toggle.ToggleWordWrapController) == null) {
        try split.registerEditorContribution(toggle.ToggleWordWrapController, .eager);
        try testing.expect(split.getContribution(toggle.ToggleWordWrapController) != null);
    }
    try testing.expectEqual(@as(usize, 1), split.viewLineCount());

    // Second toggle clears transient state and re-wraps BOTH editors.
    try toggle.ToggleWordWrapAction.runForEditor(api, editor.interface());
    try testing.expect(toggle.readTransientState(editor.model, api) == null);
    try testing.expect(editor.viewLineCount() > 1);
    try testing.expect(split.viewLineCount() > 1);

    // When configured off (or wordWrapOverride1 = .off), toggle forces wrap on,
    // and toggling again returns to override1/configured off.
    editor.setWordWrapOverride1(.off);
    try testing.expectEqual(@as(usize, 1), editor.viewLineCount());
    try toggle.ToggleWordWrapAction.runForEditor(api, editor.interface());
    try testing.expect(editor.viewLineCount() > 1);
    try toggle.ToggleWordWrapAction.runForEditor(api, editor.interface());
    try testing.expectEqual(@as(usize, 1), editor.viewLineCount());

    // Simple widgets cannot toggle word wrap.
    editor.is_simple_widget = true;
    try testing.expect(!toggle.canToggleWordWrap(api, editor.interface()));
    try toggle.ToggleWordWrapAction.runForEditor(api, editor.interface());
    try testing.expectEqual(@as(usize, 1), editor.viewLineCount());
}

test "ToggleWordWrap: syncs both sides of side-by-side diff editor and skips hidden inline original" {
    const allocator = testing.allocator;
    const io = testing.io;
    var code_editors = TestCodeEditorService.init(allocator);
    defer code_editors.deinit();
    var api = code_editors.interface();

    const long_line = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    const original = try editor_all.createFromText(allocator, io, long_line, "left.txt", 24, 6);
    defer {
        original.deinit();
        allocator.destroy(original);
    }
    const modified = try editor_all.createFromText(allocator, io, long_line, "right.txt", 24, 6);
    defer {
        modified.deinit();
        allocator.destroy(modified);
    }

    var diff = FakeDiffEditor.init(allocator, original, modified);
    defer diff.deinit();
    try code_editors.diff_editors.append(allocator, diff.interface());

    try original.attachCodeEditorService(api, null);
    if (original.getContribution(toggle.ToggleWordWrapController) == null) {
        try original.registerEditorContribution(toggle.ToggleWordWrapController, .eager);
        try testing.expect(original.getContribution(toggle.ToggleWordWrapController) != null);
    }
    try modified.attachCodeEditorService(api, null);
    if (modified.getContribution(toggle.ToggleWordWrapController) == null) {
        try modified.registerEditorContribution(toggle.ToggleWordWrapController, .eager);
        try testing.expect(modified.getContribution(toggle.ToggleWordWrapController) != null);
    }

    // Side-by-side diff: toggling modified also toggles original and refreshes diff layout.
    try toggle.ToggleWordWrapAction.runForEditor(api, modified.interface());
    try testing.expectEqual(@as(usize, 1), original.viewLineCount());
    try testing.expectEqual(@as(usize, 1), modified.viewLineCount());
    try testing.expectEqual(@as(usize, 1), diff.refresh_count);

    // Toggle back clears both.
    try toggle.ToggleWordWrapAction.runForEditor(api, original.interface());
    try testing.expect(original.viewLineCount() > 1);
    try testing.expect(modified.viewLineCount() > 1);
    try testing.expectEqual(@as(usize, 2), diff.refresh_count);

    // DiffToggleWordWrapController syncs an already-toggled model to the other side.
    var services = ServiceCollection.init(allocator);
    defer services.deinit();
    _ = try services.set(code_editor_service.code_editor_service_id, &api);
    var instantiation: InstantiationService = undefined;
    try instantiation.init(allocator, &services);
    defer instantiation.deinit();

    try toggle.writeTransientState(modified.model, .{ .word_wrap_override = .off }, api);
    try testing.expectEqual(@as(usize, 1), modified.viewLineCount());
    try testing.expect(original.viewLineCount() > 1);

    const CreateDiffContrib = struct {
        fn call(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, a: std.mem.Allocator, diff_api: IDiffEditor) !@import("../../../../../editor/browser/editorExtensions.zig").DiffEditorContribution {
            return (try toggle.DiffToggleWordWrapController.registration.create(a, diff_api, accessor)).?;
        }
    };
    const diff_contrib = try instantiation.invokeFunction(CreateDiffContrib.call, .{ allocator, diff.interface() });
    defer diff_contrib.dispose();
    try testing.expectEqual(@as(usize, 1), original.viewLineCount());
    try testing.expectEqual(toggle.IWordWrapTransientState.Override.off, toggle.readTransientState(original.model, api).?.word_wrap_override);

    // Inline mode disables toggling on the hidden left-hand editor.
    diff.side_by_side = false;
    try testing.expect(!toggle.canToggleWordWrap(api, original.interface()));
    try testing.expect(toggle.canToggleWordWrap(api, modified.interface()));
}

test "EditorWordWrapContextKeyTracker and menus mirror upstream contracts" {
    const allocator = testing.allocator;
    const io = testing.io;
    var code_editors = TestCodeEditorService.init(allocator);
    defer code_editors.deinit();
    const code_api = code_editors.interface();

    var on_active_change = event.Emitter(?*EditorInput).init(allocator);
    defer on_active_change.deinit();
    var on_visible_change = event.Emitter(void).init(allocator);
    defer on_visible_change.deinit();
    var on_close = event.Emitter(editor_service.IEditorCloseEvent).init(allocator);
    defer on_close.deinit();

    const StubEditors = struct {
        fn pane(_: *anyopaque) ?editor_common.IVisibleEditorPane {
            return null;
        }
        fn active(_: *anyopaque) ?*EditorInput {
            return null;
        }
        fn open(_: *anyopaque, _: []const u8, _: editor_service.OpenOptions) !void {}
        fn requestOpen(_: *anyopaque, _: []const u8, _: editor_service.OpenOptions, _: editor_service.EditorTarget) !void {}
        fn getEditors(_: *anyopaque, a: std.mem.Allocator) ![]editor_service.IEditorIdentifier {
            return a.alloc(editor_service.IEditorIdentifier, 0);
        }
        fn replace(_: *anyopaque, _: []const editor_service.EditorReplacement, _: editor_common.GroupIdentifier) !void {}
    };
    var stub_ctx: u8 = 0;
    const editors_api = editor_service.IEditorService{
        .context = &stub_ctx,
        .active_editor_pane_fn = StubEditors.pane,
        .active_editor_fn = StubEditors.active,
        .open_editor_fn = StubEditors.open,
        .request_open_editor = StubEditors.requestOpen,
        .get_editors = StubEditors.getEditors,
        .replace_editors = StubEditors.replace,
        .on_did_active_editor_change = &on_active_change,
        .on_did_visible_editors_change = &on_visible_change,
        .on_did_close_editor = &on_close,
    };

    var context_keys = contextkey.ContextKeyService.init(allocator);
    defer context_keys.deinit();

    var tracker = toggle.EditorWordWrapContextKeyTracker{};
    try tracker.start(editors_api, code_api, context_keys.interface());
    defer tracker.deinit();

    const keys_api = context_keys.interface();
    try testing.expect(!keys_api.getContextKeyValue(toggle.can_toggle_word_wrap_key).boolean);
    try testing.expect(!keys_api.getContextKeyValue(toggle.editor_word_wrap_key).boolean);

    const editor = try editor_all.createFromText(allocator, io, "0123456789abcdefghijklmnopqrstuvwxyz", "ctx.txt", 20, 4);
    try editor.attachCodeEditorService(code_api, null);
    if (editor.getContribution(toggle.ToggleWordWrapController) == null) {
        try editor.registerEditorContribution(toggle.ToggleWordWrapController, .eager);
        try testing.expect(editor.getContribution(toggle.ToggleWordWrapController) != null);
    }
    code_editors.active = editor;
    try on_active_change.fire(null);

    try testing.expect(keys_api.getContextKeyValue(toggle.can_toggle_word_wrap_key).boolean);
    try testing.expect(keys_api.getContextKeyValue(toggle.editor_word_wrap_key).boolean);

    try toggle.ToggleWordWrapAction.runForEditor(code_api, editor.interface());
    try testing.expect(keys_api.getContextKeyValue(toggle.can_toggle_word_wrap_key).boolean);
    try testing.expect(!keys_api.getContextKeyValue(toggle.editor_word_wrap_key).boolean);

    // Disposing the active editor resets the tracked context keys safely.
    code_editors.active = null;
    editor.deinit();
    allocator.destroy(editor);
    try testing.expect(!keys_api.getContextKeyValue(toggle.can_toggle_word_wrap_key).boolean);
    try testing.expect(!keys_api.getContextKeyValue(toggle.editor_word_wrap_key).boolean);

    // Verify menu registrations.
    var menus = actions.MenuRegistry.init(allocator);
    defer menus.deinit();
    try toggle.registerMenus(&menus);

    const view_items = menus.getMenuItems(actions.menu_ids.MenubarViewMenu);
    try testing.expectEqual(@as(usize, 1), view_items.len);
    try testing.expectEqualStrings(toggle.TOGGLE_WORD_WRAP_ID, view_items[0].command.command.id);
    try testing.expectEqualStrings("&&Word Wrap", view_items[0].command.command.title);
    try testing.expectEqualStrings("6_editor", view_items[0].command.group);
    try testing.expect(view_items[0].command.command.precondition != null);
    try testing.expect(view_items[0].command.command.toggled != null);

    const title_items = menus.getMenuItems(actions.menu_ids.EditorTitle);
    try testing.expectEqual(@as(usize, 2), title_items.len);
    try testing.expectEqualStrings("Disable wrapping for this file", title_items[0].command.command.title);
    try testing.expectEqualStrings("Enable wrapping for this file", title_items[1].command.command.title);
    try testing.expectEqualStrings("word-wrap", title_items[0].command.command.icon.?);
}
