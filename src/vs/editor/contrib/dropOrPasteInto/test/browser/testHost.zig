// Focused host adapter for the portable paste/drop controller tests.
//
// It supplies the same narrow callbacks a terminal host would: model and
// selection snapshots, editor state notifications, clipboard metadata writes,
// a quick-pick boundary and a synchronous bulk-edit applier. No TUI or DOM is
// involved.
const std = @import("std");
const Allocator = std.mem.Allocator;

const TestModel = @import("../../../../test/common/port/testSupport.zig").TestModel;
const TextModel = @import("../../../../common/model/textModel.zig").TextModel;
const model_mod = @import("../../../../common/model.zig");
const String = @import("../../../../../base/common/strings.zig").String;
const Selection = @import("../../../../common/core/selection.zig").Selection;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const languages = @import("../../../../common/languages.zig");
const bulk_edit = @import("../../../../browser/services/bulkEditService.zig");
const snippet_parser = @import("../../../snippet/browser/snippetParser.zig");
const action_list = @import("../../../../../platform/actionWidget/browser/actionList.zig");
const action_widget = @import("../../../../../platform/actionWidget/browser/actionWidget.zig");
const post_edit = @import("../../browser/postEditWidget.zig");
const cancellation = @import("../../../../../base/common/cancellation.zig");
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;

pub const TestHost = struct {
    allocator: Allocator,
    test_model: TestModel,
    selection: Selection = Selection.init(1, 1, 1, 1),
    text_focus: bool = true,
    paste_as_enabled: bool = true,
    paste_selector_after_paste: bool = true,
    drop_selector_after_drop: bool = true,
    read_only: bool = false,
    undo_fails: bool = false,
    apply_fails: bool = false,
    paste_preferences: []const []const u8 = &.{},
    drop_preferences: []const []const u8 = &.{},
    watchers: std.array_list.Managed(post_edit.StateListener),
    picker_items: []const post_edit.PickerItem = &.{},
    picker_active_index: usize = 0,
    actions: []post_edit.PickerItem = &.{},
    delegate: ?action_list.IActionListDelegate = null,
    picker_completion: ?post_edit.PickCompletion = null,
    picker_show_count: usize = 0,
    picker_hide_count: usize = 0,
    notification_count: usize = 0,
    last_error: ?[]u8 = null,
    clipboard_metadata: ?[]u8 = null,
    clipboard_mime: ?[]u8 = null,
    last_drop_position: ?Position = null,
    clear_internal_state_count: usize = 0,
    command_count: usize = 0,

    pub fn init(allocator: Allocator, text: []const u8) !TestHost {
        return .{
            .allocator = allocator,
            .test_model = try TestModel.init(allocator, text, "plaintext"),
            .watchers = std.array_list.Managed(post_edit.StateListener).init(allocator),
        };
    }

    pub fn deinit(self: *TestHost) void {
        self.test_model.deinit();
        self.watchers.deinit();
        self.allocator.free(self.actions);
        if (self.last_error) |value| self.allocator.free(value);
        if (self.clipboard_metadata) |value| self.allocator.free(value);
        if (self.clipboard_mime) |value| self.allocator.free(value);
    }

    pub fn textModel(self: *TestHost) *TextModel {
        return self.test_model.model;
    }

    pub fn getValue(self: *TestHost) ![]u8 {
        const value = try self.test_model.model.getValueInRange(
            Range.init(1, 1, self.test_model.model.getLineCount(), self.test_model.model.getLineMaxColumn(self.test_model.model.getLineCount())),
            .TextDefined,
        );
        defer value.deinit();
        return self.allocator.dupe(u8, value.items);
    }

    pub fn setValue(self: *TestHost, text: []const u8) !void {
        const line_count = self.test_model.model.getLineCount();
        const end_column = self.test_model.model.getLineMaxColumn(line_count);
        var operations = [_]model_mod.IdentifiedSingleEditOperation{
            .init(Range.init(1, 1, line_count, end_column), String.initBorrowed(text)),
        };
        if (try self.test_model.model.pushEditOperations(null, &operations, null, null)) |cursor_state| {
            self.test_model.model.getAllocator().free(cursor_state);
        }
    }

    pub fn contentChanged(self: *TestHost, text: []const u8) !void {
        try self.setValue(text);
        self.notifyStateChanged();
    }

    pub fn notifyStateChanged(self: *TestHost) void {
        const copy = self.allocator.dupe(post_edit.StateListener, self.watchers.items) catch return;
        defer self.allocator.free(copy);
        for (copy) |listener| listener.changed(listener.context);
    }

    const WatchRegistration = struct {
        host: *TestHost,
        listener: post_edit.StateListener,
    };

    pub fn watch(context: *anyopaque, listener: post_edit.StateListener) anyerror!IDisposable {
        const self: *TestHost = @ptrCast(@alignCast(context));
        try self.watchers.append(listener);
        const registration = try self.allocator.create(WatchRegistration);
        registration.* = .{ .host = self, .listener = listener };
        return .{ .context = registration, .disposeFn = disposeWatch };
    }

    fn disposeWatch(context: *anyopaque) void {
        const registration: *WatchRegistration = @ptrCast(@alignCast(context));
        const self = registration.host;
        for (self.watchers.items, 0..) |existing, index| {
            if (existing.context == registration.listener.context and existing.changed == registration.listener.changed) {
                _ = self.watchers.orderedRemove(index);
                break;
            }
        }
        self.allocator.destroy(registration);
    }

    pub fn getSelections(context: *anyopaque, allocator: Allocator) anyerror![]Selection {
        const self: *TestHost = @ptrCast(@alignCast(context));
        const result = try allocator.alloc(Selection, 1);
        result[0] = self.selection;
        return result;
    }

    pub fn applyWorkspaceEdit(
        context: *anyopaque,
        edit: languages.WorkspaceEdit,
        token: cancellation.CancellationToken,
        callback: post_edit.ApplyCallback,
    ) anyerror!?IDisposable {
        const self: *TestHost = @ptrCast(@alignCast(context));
        if (self.apply_fails) {
            callback.complete(callback.context, error.TestApplyFailed);
            return null;
        }
        // Apply in reverse order so earlier ranges remain valid.
        var index = edit.edits.len;
        while (index > 0) {
            index -= 1;
            switch (edit.edits[index]) {
                .text => |text_edit| {
                    const range = text_edit.range orelse continue;
                    const parsed = try snippet_parser.parse(self.allocator, text_edit.text, false, false);
                    defer parsed.deinit();
                    const insert = try parsed.toString(self.allocator);
                    defer self.allocator.free(insert);
                    var operations = [_]model_mod.IdentifiedSingleEditOperation{
                        .init(range, if (insert.len == 0) null else String.initBorrowed(insert)),
                    };
                    if (try self.test_model.model.pushEditOperations(null, &operations, null, null)) |cursor_state| {
                        self.test_model.model.getAllocator().free(cursor_state);
                    }
                },
                .file => {},
            }
        }
        callback.complete(callback.context, bulk_edit.IBulkEditResult{ .is_applied = true });
        _ = token;
        return null;
    }

    pub fn undo(context: *anyopaque, text_model: *TextModel) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        if (self.undo_fails) return error.TestUndoFailed;
        try text_model.undo();
    }

    pub fn notifyError(context: *anyopaque, message: []const u8) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.notification_count += 1;
        if (self.last_error) |value| self.allocator.free(value);
        self.last_error = self.allocator.dupe(u8, message) catch null;
    }

    pub fn pickerShow(context: *anyopaque, items: []const post_edit.PickerItem, active_index: usize, completion: post_edit.PickCompletion) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.picker_items = items;
        self.picker_active_index = active_index;
        self.picker_completion = completion;
        self.picker_show_count += 1;
    }

    pub fn pickerHide(context: *anyopaque) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.picker_hide_count += 1;
        self.completePick(null);
    }

    fn showActions(context: *anyopaque, items: []const action_list.IActionListItem, delegate: action_list.IActionListDelegate, _: @import("../../../../../platform/contextview/browser/contextMenuHandler.zig").Anchor) !void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        const entries = try self.allocator.alloc(post_edit.PickerItem, items.len);
        for (entries, items, 0..) |*entry, item, i| {
            entry.* = .{ .label = item.label, .edit_index = item.item };
            if (item.group.?.icon == .check) self.picker_active_index = i;
        }
        self.allocator.free(self.actions);
        self.actions = entries;
        self.picker_items = entries;
        self.delegate = delegate;
        self.picker_show_count += 1;
    }

    fn hideActions(context: *anyopaque, owner: ?*anyopaque) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        const delegate = self.delegate orelse return;
        if (owner != null and owner != delegate.context) return;
        self.completePick(null);
    }

    fn actionsVisible(context: *anyopaque) bool {
        const self: *TestHost = @ptrCast(@alignCast(context));
        return self.delegate != null;
    }

    fn runAction(_: *anyopaque, _: action_widget.Action) void {}

    pub fn completePick(self: *TestHost, index: ?usize) void {
        if (self.delegate) |delegate| {
            self.delegate = null;
            delegate.on_hide(delegate.context, index == null);
            if (index) |selected| delegate.on_select(delegate.context, selected, false) catch unreachable;
            return;
        }
        const completion = self.picker_completion orelse return;
        self.picker_completion = null;
        completion.complete(completion.context, index);
    }

    pub fn writeClipboardMetadata(context: *anyopaque, mime_type: []const u8, value: []const u8) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        if (self.clipboard_metadata) |old| self.allocator.free(old);
        if (self.clipboard_mime) |old| self.allocator.free(old);
        self.clipboard_mime = try self.allocator.dupe(u8, mime_type);
        self.clipboard_metadata = try self.allocator.dupe(u8, value);
    }

    pub fn clearInternalState(context: *anyopaque) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.clear_internal_state_count += 1;
    }

    pub fn getPastePreferences(context: *anyopaque, text_model: *TextModel) []const []const u8 {
        const self: *TestHost = @ptrCast(@alignCast(context));
        _ = text_model;
        return self.paste_preferences;
    }

    pub fn getDropPreferences(context: *anyopaque, text_model: *TextModel) []const []const u8 {
        const self: *TestHost = @ptrCast(@alignCast(context));
        _ = text_model;
        return self.drop_preferences;
    }

    pub fn setDropPosition(context: *anyopaque, position: Position) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.last_drop_position = position;
        self.selection = Selection.init(position.lineNumber, position.column, position.lineNumber, position.column);
    }

    pub fn executeCommand(context: *anyopaque, command_id: []const u8) anyerror!void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        _ = command_id;
        self.command_count += 1;
    }

    pub fn postHost(self: *TestHost) post_edit.Host {
        return .{
            .context = self,
            .get_model = getModel,
            .focus = focus,
            .watch_editor_state = watch,
            .watch_model_content = watch,
            .apply_workspace_edit = applyWorkspaceEdit,
            .undo = undo,
            .decoration_owner_id = 0,
            .notification = .{ .context = self, .err = notifyError },
            .action_widget = .{ .context = self, .show_fn = showActions, .hide_fn = hideActions, .visible_fn = actionsVisible, .action_fn = runAction },
            .picker = .{ .context = self, .show = pickerShow, .hide = pickerHide },
        };
    }

    pub fn getModel(context: *anyopaque) ?*TextModel {
        const self: *TestHost = @ptrCast(@alignCast(context));
        return self.test_model.model;
    }

    pub fn focus(context: *anyopaque) void {
        const self: *TestHost = @ptrCast(@alignCast(context));
        self.text_focus = true;
    }

    pub fn isReadOnly(context: *anyopaque) bool {
        const self: *TestHost = @ptrCast(@alignCast(context));
        return self.read_only;
    }

    pub fn isPasteAsEnabled(context: *anyopaque) bool {
        const self: *TestHost = @ptrCast(@alignCast(context));
        return self.paste_as_enabled;
    }

    pub fn showPasteSelectorAfterPaste(context: *anyopaque) bool {
        const self: *TestHost = @ptrCast(@alignCast(context));
        return self.paste_selector_after_paste;
    }

    pub fn showDropSelectorAfterDrop(context: *anyopaque) bool {
        const self: *TestHost = @ptrCast(@alignCast(context));
        return self.drop_selector_after_drop;
    }

    pub fn hasTextFocus(context: *anyopaque) bool {
        const self: *TestHost = @ptrCast(@alignCast(context));
        return self.text_focus;
    }
};
