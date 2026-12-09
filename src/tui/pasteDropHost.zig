// Terminal host for the portable copy/paste/drop contribution in
// `src/vs/editor/contrib/dropOrPasteInto/browser/`.
//
// The browser controller is created per editor by `CopyPasteController` and
// observes DOM `copy`/`cut`/`paste`/`drop` events; the terminal has neither a
// DOM nor a multi-format system clipboard. This module supplies the same host
// seams:
// - the editor boundary (`Editor.pasteText`) asks a binding to handle
//   bracketed or explicit paste from a `VSDataTransfer` that carries `text/plain` plus the
//   in-process clipboard metadata written by the copy command;
// - explicit copy/cut commands build the `ClipboardCopyEvent` from the
//   editor's plain-text copy data and write text + metadata through
//   `ClipboardService`;
// - synthetic drops call `DropIntoEditorController.onDropIntoEditor` with a
//   `VSDataTransfer` (there is no terminal drag source yet).
//
// Keybindings (declared by the clipboard contribution and registered in the
// editor keybinding host): `Ctrl+C`/`Ctrl+Insert` copy, `Ctrl+X`/`Shift+Delete`
// cut, `Ctrl+V`/`Shift+Insert` paste. Terminal focus routes keys to the pty
// first, so `Ctrl+C` stays the shell interrupt while this host owns the editor
// copy path.
//
// The post-edit picker is rendered with the window's quick-input service: the
// manager's `Picker` contract becomes a quick pick whose active item preserves
// the currently applied edit, whose accepted item selects another variant, and
// whose dismissal leaves the default edit in place.
//
// Terminal host gaps:
// - there is no OS drag source, so drops are synthetic;
// - rich-text (HTML) clipboard data and block/multicursor paste spread are not
//   produced by the terminal editor.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const clipboard_mod = @import("clipboardService.zig");
const ClipboardService = clipboard_mod.ClipboardService;
const configuration = @import("../vs/platform/configuration/common/configuration.zig");
const IConfigurationService = configuration.IConfigurationService;
const bulk_edit = @import("../vs/editor/browser/services/bulkEditService.zig");
const lifecycle = @import("../vs/base/common/lifecycle.zig");
const IDisposable = lifecycle.IDisposable;
const data_transfer = @import("../vs/base/common/dataTransfer.zig");
const mime = @import("../vs/base/common/mime.zig");
const languages = @import("../vs/editor/common/languages.zig");
const features = @import("../vs/editor/common/services/languageFeatures.zig");
const TextModel = @import("../vs/editor/common/model/textModel.zig").TextModel;
const Position = @import("../vs/editor/common/core/position.zig").Position;
const Range = @import("../vs/editor/common/core/range.zig").Range;
const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
const cursor_events = @import("../vs/editor/common/cursorEvents.zig");
const model_events = @import("../vs/editor/common/textModelEvents.zig");
const editor_mod = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const controller_mod = @import("../vs/editor/contrib/dropOrPasteInto/browser/copyPasteController.zig");
const drop_mod = @import("../vs/editor/contrib/dropOrPasteInto/browser/dropIntoEditorController.zig");
const post_edit = @import("../vs/editor/contrib/dropOrPasteInto/browser/postEditWidget.zig");
const quick_input_mod = @import("../vs/platform/quickinput/common/quickInput.zig");

/// Workbench services the host binds to. `bulk_edit` applies provider
/// workspace edits; `configuration` supplies the `editor.pasteAs.*`,
/// `editor.dropIntoEditor.*` and clipboard options.
pub const Services = struct {
    io: Io,
    clipboard: *ClipboardService,
    language_features: features.ILanguageFeaturesService,
    bulk_edit: bulk_edit.IBulkEditService,
    configuration: ?IConfigurationService = null,
    /// User-visible error boundary (status hint or editor message).
    notify_context: *anyopaque = undefined,
    notify: ?*const fn (context: *anyopaque, message: []const u8) void = null,
    /// The post-edit widget's "Show paste/drop options..." affordance.
    status_context: *anyopaque = undefined,
    show_status: ?*const fn (context: *anyopaque, label: []const u8) void = null,
    hide_status: ?*const fn (context: *anyopaque) void = null,
    /// Whether the binding's editor currently owns text focus. Null means the
    /// single-editor test host, which is always focused.
    focus_context: *anyopaque = undefined,
    has_text_focus: ?*const fn (context: *anyopaque, editor: *Editor) bool = null,
    /// Window quick-pick service used for the post-paste/drop variant picker.
    /// When absent (bare test host) the picker completes as "no selection".
    quick_input: ?quick_input_mod.IQuickInputService = null,
};

pub const PasteDropHost = struct {
    allocator: Allocator,
    services: Services,
    shared: controller_mod.CopyPasteControllerShared,
    bindings: std.ArrayList(*Binding),
    /// Heap copy of `Services.language_features`; the per-editor controllers
    /// retain this pointer for their lifetime.
    language_features: *features.ILanguageFeaturesService,

    pub fn init(allocator: Allocator, services: Services) !*PasteDropHost {
        const self = try allocator.create(PasteDropHost);
        errdefer allocator.destroy(self);
        const language_features = try allocator.create(features.ILanguageFeaturesService);
        errdefer allocator.destroy(language_features);
        language_features.* = services.language_features;
        self.* = .{
            .allocator = allocator,
            .services = services,
            .shared = controller_mod.CopyPasteControllerShared.init(allocator),
            .bindings = .empty,
            .language_features = language_features,
        };
        return self;
    }

    pub fn deinit(self: *PasteDropHost) void {
        while (self.bindings.items.len > 0) {
            const binding = self.bindings.pop().?;
            binding.destroy();
        }
        self.bindings.deinit(self.allocator);
        self.shared.deinit();
        self.allocator.destroy(self.language_features);
    }

    pub fn bindingCount(self: *const PasteDropHost) usize {
        return self.bindings.items.len;
    }

    pub fn findBinding(self: *PasteDropHost, editor: *Editor) ?*Binding {
        for (self.bindings.items) |binding| {
            if (binding.editor == editor) return binding;
        }
        return null;
    }

    /// Attaches the per-editor controllers. Idempotent: the workbench calls
    /// this for freshly created, restored and refreshed editors.
    pub fn attach(self: *PasteDropHost, editor: *Editor) !void {
        if (self.findBinding(editor) != null or editor.paste_drop_boundary != null) return;
        const binding = try Binding.create(self, editor);
        errdefer binding.destroy();
        try self.bindings.append(self.allocator, binding);
        binding.dispose_listener = editor.on_will_dispose.listen(binding, Binding.onEditorWillDispose) catch |err| {
            _ = self.bindings.pop();
            return err;
        };
        editor.attachPasteDropBoundary(.{ .context = binding, .paste = Binding.boundaryPaste });
    }

    /// Detaches one editor. Normally the editor's `on_will_dispose` event does
    /// this; the explicit hook exists for hosts that tear a view down early.
    pub fn detach(self: *PasteDropHost, editor: *Editor) void {
        const binding = self.findBinding(editor) orelse return;
        self.removeBinding(binding);
        binding.destroy();
    }

    fn removeBinding(self: *PasteDropHost, binding: *Binding) void {
        for (self.bindings.items, 0..) |candidate, index| {
            if (candidate != binding) continue;
            _ = self.bindings.orderedRemove(index);
            return;
        }
    }

    /// Editor boundary entry point for bracketed paste.
    pub fn paste(self: *PasteDropHost, editor: *Editor, text: []const u8) !bool {
        const binding = self.findBinding(editor) orelse return false;
        return binding.pasteFromTransfer(text);
    }

    /// Explicit paste command (`editor.action.clipboardPasteAction`).
    pub fn pasteFromClipboard(self: *PasteDropHost, editor: *Editor) !bool {
        const binding = self.findBinding(editor) orelse return false;
        if (!binding.hasTextFocus() or editor.isReadOnly()) return false;
        const text = self.services.clipboard.text orelse return false;
        // Like TextAreaEditContextInput.onWillPaste, an unhandled event
        // continues to the editor's default text insertion.
        try editor.pasteText(text);
        return true;
    }

    /// Copy/cut command (`editor.action.clipboardCopyAction` /
    /// `editor.action.clipboardCutAction`). The plain text is written first,
    /// then the controller writes the copy metadata for the same text.
    pub fn copy(self: *PasteDropHost, editor: *Editor, cut: bool) !void {
        const binding = self.findBinding(editor) orelse return;
        if (cut and editor.isReadOnly()) return;
        const empty_selection_clipboard = if (self.services.configuration) |config|
            config.getBool("editor.emptySelectionClipboard", true)
        else
            true;
        var data = try editor.getDataToCopy(self.allocator, empty_selection_clipboard);
        defer data.deinit();
        try self.services.clipboard.interface().writeText(data.text);
        binding.paste_controller.handleCopy(.{
            .source_ranges = data.source_ranges,
            .is_from_empty_selection = data.is_from_empty_selection,
            .is_block = data.is_block,
        });
        if (cut) try editor.cutSelection(empty_selection_clipboard) else editor.flashRanges(data.source_ranges);
    }

    pub fn changePasteType(self: *PasteDropHost, editor: *Editor) void {
        const binding = self.findBinding(editor) orelse return;
        binding.paste_controller.changePasteType();
    }

    pub fn changeDropType(self: *PasteDropHost, editor: *Editor) void {
        const binding = self.findBinding(editor) orelse return;
        binding.drop_controller.changeDropType();
    }

    pub fn selectPasteEdit(self: *PasteDropHost, editor: *Editor, index: usize) void {
        const binding = self.findBinding(editor) orelse return;
        binding.paste_controller.selectPasteEdit(index);
    }

    pub fn selectDropEdit(self: *PasteDropHost, editor: *Editor, index: usize) void {
        const binding = self.findBinding(editor) orelse return;
        binding.drop_controller.selectDropEdit(index);
    }

    pub fn finishedPaste(self: *PasteDropHost, editor: *Editor) ?bool {
        const binding = self.findBinding(editor) orelse return true;
        return binding.paste_controller.finishedPaste();
    }

    pub fn finishedDrop(self: *PasteDropHost, editor: *Editor) ?bool {
        const binding = self.findBinding(editor) orelse return true;
        return binding.drop_controller.finishedDrop();
    }

    /// Host entry point for a `text/uri-list` or `text/plain` drop. The
    /// terminal has no OS drag source yet, so tests and a future drag adapter
    /// call this with a `VSDataTransfer`.
    pub fn dropAt(self: *PasteDropHost, editor: *Editor, position: Position, transfer: *const data_transfer.VSDataTransfer) void {
        const binding = self.findBinding(editor) orelse return;
        binding.drop_controller.onDropIntoEditor(position, transfer);
    }
};

/// One editor's controller/host context. The controller host callbacks use the
/// binding itself as their opaque context, so the pointer stays stable for the
/// lifetime of the editor view.
pub const Binding = struct {
    allocator: Allocator,
    host: *PasteDropHost,
    editor: *Editor,
    paste_controller: controller_mod.CopyPasteController,
    drop_controller: drop_mod.DropIntoEditorController,
    dispose_listener: usize = 0,
    preferences_arena: std.heap.ArenaAllocator,
    picker_session: ?*PickerSession = null,
    disposed: bool = false,

    fn create(host: *PasteDropHost, editor: *Editor) !*Binding {
        const allocator = host.allocator;
        const self = try allocator.create(Binding);
        errdefer allocator.destroy(self);
        var preferences_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer preferences_arena.deinit();
        // The host callbacks below read `editor`/`host` while the controllers
        // initialize (the post-edit manager registers its model watcher), so
        // the fields must be live before `init`.
        self.* = .{
            .allocator = allocator,
            .host = host,
            .editor = editor,
            .paste_controller = undefined,
            .drop_controller = undefined,
            .preferences_arena = preferences_arena,
        };
        self.paste_controller = try controller_mod.CopyPasteController.init(
            allocator,
            host.services.io,
            self.pasteEditorHost(),
            &host.shared,
            host.language_features,
        );
        errdefer self.paste_controller.deinit();
        self.drop_controller = try drop_mod.DropIntoEditorController.init(
            allocator,
            self.dropEditorHost(),
            host.language_features,
        );
        return self;
    }

    fn onEditorWillDispose(_: void, self: *Binding) anyerror!void {
        self.host.removeBinding(self);
        self.destroy();
    }

    fn destroy(self: *Binding) void {
        if (self.disposed) return;
        self.disposed = true;
        self.editor.detachPasteDropBoundary(self);
        if (self.dispose_listener != 0) {
            self.editor.on_will_dispose.unlisten(self.dispose_listener);
            self.dispose_listener = 0;
        }
        if (self.picker_session) |session| session.hide();
        self.paste_controller.deinit();
        self.drop_controller.deinit();
        self.preferences_arena.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn configBool(self: *Binding, key: []const u8, default: bool) bool {
        const config = self.host.services.configuration orelse return default;
        return config.getBool(key, default);
    }

    fn readPreferences(self: *Binding, key: []const u8) []const []const u8 {
        _ = self.preferences_arena.reset(.retain_capacity);
        const config = self.host.services.configuration orelse return &.{};
        const value = config.getValue(key) orelse return &.{};
        const array = switch (value.*) {
            .array => |list| list,
            else => return &.{},
        };
        const arena = self.preferences_arena.allocator();
        const result = arena.alloc([]const u8, array.items.len) catch return &.{};
        var count: usize = 0;
        for (array.items) |item| {
            switch (item) {
                .string => |text| {
                    result[count] = text;
                    count += 1;
                },
                else => {},
            }
        }
        return result[0..count];
    }

    fn hasTextFocus(self: *Binding) bool {
        if (self.host.services.has_text_focus) |callback| {
            return callback(self.host.services.focus_context, self.editor);
        }
        return true;
    }

    // ─── Boundary (bracketed paste) ────────────────────────────────────────

    fn boundaryPaste(context: *anyopaque, text: []const u8) anyerror!bool {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.pasteFromTransfer(text);
    }

    fn pasteFromTransfer(self: *Binding, text: []const u8) !bool {
        var transfer = data_transfer.VSDataTransfer.init(self.allocator);
        defer transfer.deinit();
        try transfer.append(mime.Mimes.text, data_transfer.createStringDataTransferItem(text, null));
        if (self.host.services.clipboard.metadataFor(text, controller_mod.vscodeClipboardMime)) |metadata| {
            try transfer.append(
                controller_mod.vscodeClipboardMime,
                data_transfer.createStringDataTransferItem(metadata, null),
            );
        }
        var event = controller_mod.ClipboardPasteEvent{ .data_transfer = &transfer };
        self.paste_controller.handlePaste(&event);
        return event.handled;
    }

    // ─── PasteEditorHost ───────────────────────────────────────────────────

    fn pasteEditorHost(self: *Binding) controller_mod.PasteEditorHost {
        return .{
            .context = self,
            .has_text_focus = hasTextFocusCallback,
            .get_model = getModelCallback,
            .get_selections = getSelectionsCallback,
            .is_read_only = isReadOnlyCallback,
            .is_paste_as_enabled = isPasteAsEnabledCallback,
            .show_paste_selector_after_paste = showPasteSelectorAfterPasteCallback,
            .focus = focusCallback,
            .trigger_paste = triggerPasteCallback,
            .watch_editor_state = watchEditorStateCallback,
            .execute_command = executeCommandCallback,
            .write_clipboard_metadata = writeClipboardMetadataCallback,
            .clear_clipboard_internal_state = clearClipboardInternalStateCallback,
            .get_paste_as_preferences = getPasteAsPreferencesCallback,
            .post_edit = self.postEditHost(),
        };
    }

    fn hasTextFocusCallback(context: *anyopaque) bool {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.hasTextFocus();
    }

    fn getModelCallback(context: *anyopaque) ?*TextModel {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.editor.getModel();
    }

    fn getSelectionsCallback(context: *anyopaque, allocator: Allocator) anyerror![]Selection {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.editor.getSelectionsWithAllocator(allocator);
    }

    fn isReadOnlyCallback(context: *anyopaque) bool {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.editor.isReadOnly();
    }

    fn isPasteAsEnabledCallback(context: *anyopaque) bool {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.configBool("editor.pasteAs.enabled", true);
    }

    fn showPasteSelectorAfterPasteCallback(context: *anyopaque) bool {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.configBool("editor.pasteAs.showPasteSelector", true);
    }

    fn focusCallback(_: *anyopaque) void {}

    fn triggerPasteCallback(context: *anyopaque, payload: controller_mod.PastePayload) anyerror!void {
        const self: *Binding = @ptrCast(@alignCast(context));
        try self.editor.insertPastePayload(payload.text);
    }

    fn executeCommandCallback(context: *anyopaque, command_id: []const u8) anyerror!void {
        const self: *Binding = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, command_id, "editor.action.clipboardPasteAction")) {
            _ = try self.pasteFromTransfer(self.host.services.clipboard.text orelse "");
            return;
        }
        if (std.mem.eql(u8, command_id, controller_mod.changePasteTypeCommandId)) {
            self.paste_controller.changePasteType();
            return;
        }
        return error.UnsupportedPasteCommand;
    }

    fn writeClipboardMetadataCallback(context: *anyopaque, mime_type: []const u8, value: []const u8) anyerror!void {
        const self: *Binding = @ptrCast(@alignCast(context));
        try self.host.services.clipboard.writeMetadata(mime_type, value);
    }

    fn clearClipboardInternalStateCallback(_: *anyopaque) void {}

    fn getPasteAsPreferencesCallback(context: *anyopaque, _: *TextModel) []const []const u8 {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.readPreferences("editor.pasteAs.preferences");
    }

    // ─── DropEditorHost ────────────────────────────────────────────────────

    fn dropEditorHost(self: *Binding) drop_mod.DropEditorHost {
        return .{
            .context = self,
            .get_model = getModelCallback,
            .focus = focusCallback,
            .set_position = setPositionCallback,
            .show_drop_selector_after_drop = showDropSelectorAfterDropCallback,
            .watch_editor_state = watchEditorStateCallback,
            .get_drop_preferences = getDropPreferencesCallback,
            .post_edit = self.postEditHost(),
        };
    }

    fn setPositionCallback(context: *anyopaque, position: Position) anyerror!void {
        const self: *Binding = @ptrCast(@alignCast(context));
        try self.editor.setPosition(position);
    }

    fn showDropSelectorAfterDropCallback(context: *anyopaque) bool {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.configBool("editor.dropIntoEditor.showDropSelector", true);
    }

    fn getDropPreferencesCallback(context: *anyopaque, _: *TextModel) []const []const u8 {
        const self: *Binding = @ptrCast(@alignCast(context));
        return self.readPreferences("editor.dropIntoEditor.preferences");
    }

    // ─── post-edit host ────────────────────────────────────────────────────

    fn postEditHost(self: *Binding) post_edit.Host {
        return .{
            .context = self,
            .get_model = getModelCallback,
            .focus = focusCallback,
            .watch_editor_state = watchEditorStateCallback,
            .watch_model_content = watchModelContentCallback,
            .apply_workspace_edit = applyWorkspaceEditCallback,
            .undo = undoCallback,
            .decoration_owner_id = 0,
            .notification = .{ .context = self, .err = notifyErrorCallback },
            .picker = .{ .context = self, .show = pickerShowCallback, .hide = pickerHideCallback },
            .show_selector = showSelectorCallback,
            .hide_selector = hideSelectorCallback,
        };
    }

    fn notifyErrorCallback(context: *anyopaque, message: []const u8) void {
        const self: *Binding = @ptrCast(@alignCast(context));
        if (self.host.services.notify) |notify| {
            notify(self.host.services.notify_context, message);
        } else {
            self.editor.setMessage("{s}", .{message});
        }
    }

    /// One quick-pick session for the post-edit manager's picker request.
    /// Labels are copied because the manager frees its request arena as soon
    /// as we report a selection.
    const PickerSession = struct {
        allocator: Allocator,
        binding: *Binding,
        quick_input: quick_input_mod.IQuickInputService,
        completion: post_edit.PickCompletion,
        arena: std.heap.ArenaAllocator,
        items: []quick_input_mod.QuickPickItem = &.{},
        active_id: []const u8 = "",
        selected: ?usize = null,
        done: bool = false,

        fn create(
            binding: *Binding,
            input: quick_input_mod.IQuickInputService,
            items: []const post_edit.PickerItem,
            active_index: usize,
            completion: post_edit.PickCompletion,
        ) !*PickerSession {
            const allocator = binding.allocator;
            const self = try allocator.create(PickerSession);
            errdefer allocator.destroy(self);
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const a = arena.allocator();
            const quick_items = try a.alloc(quick_input_mod.QuickPickItem, items.len);
            for (items, quick_items, 0..) |item, *out, index| {
                const edit_index = item.edit_index orelse index;
                out.* = .{ .item = .{
                    .id = try std.fmt.allocPrint(a, "{d}", .{edit_index}),
                    .label = try a.dupe(u8, item.label),
                    .description = try a.dupe(u8, item.description),
                } };
            }
            self.* = .{
                .allocator = allocator,
                .binding = binding,
                .quick_input = input,
                .completion = completion,
                .arena = arena,
                .items = quick_items,
                .active_id = try std.fmt.allocPrint(a, "{d}", .{active_index}),
            };
            return self;
        }

        fn show(self: *PickerSession) !void {
            try self.quick_input.showSession(.{
                .items = self.items,
                .active_id = self.active_id,
                .placeholder = "Select paste/drop edit",
                .title = "Paste/Drop Options",
            }, .{
                .context = self,
                .on_accept = onAccept,
                .on_hide = onHide,
            });
        }

        /// Hides the quick pick; the hide callback completes with "cancelled".
        fn hide(self: *PickerSession) void {
            self.quick_input.hideSession(self);
        }

        fn onAccept(context: *anyopaque, _: []const u8, selected_ids: []const []const u8) void {
            const self: *PickerSession = @ptrCast(@alignCast(context));
            if (self.done) return;
            self.done = true;
            if (selected_ids.len > 0) {
                self.selected = std.fmt.parseInt(usize, selected_ids[0], 10) catch null;
            }
            self.quick_input.hideSession(self);
            self.finish();
        }

        fn onHide(context: *anyopaque) void {
            const self: *PickerSession = @ptrCast(@alignCast(context));
            if (self.done) return;
            self.done = true;
            self.finish();
        }

        fn finish(self: *PickerSession) void {
            const binding = self.binding;
            const allocator = self.allocator;
            const completion = self.completion;
            const selected = self.selected;
            if (binding.picker_session == self) binding.picker_session = null;
            // The manager frees its request (and the item labels) inside this
            // callback, so report before releasing our copies.
            completion.complete(completion.context, selected);
            self.arena.deinit();
            allocator.destroy(self);
        }
    };

    fn pickerShowCallback(context: *anyopaque, items: []const post_edit.PickerItem, active_index: usize, completion: post_edit.PickCompletion) void {
        const self: *Binding = @ptrCast(@alignCast(context));
        if (self.picker_session) |session| session.hide();
        const input = self.host.services.quick_input orelse {
            completion.complete(completion.context, null);
            return;
        };
        const session = PickerSession.create(self, input, items, active_index, completion) catch {
            completion.complete(completion.context, null);
            return;
        };
        self.picker_session = session;
        session.show() catch {
            self.picker_session = null;
            completion.complete(completion.context, null);
            session.arena.deinit();
            self.allocator.destroy(session);
        };
    }

    fn pickerHideCallback(context: *anyopaque) void {
        const self: *Binding = @ptrCast(@alignCast(context));
        if (self.picker_session) |session| session.hide();
    }

    fn showSelectorCallback(context: *anyopaque, command_id: []const u8, label: []const u8) void {
        _ = command_id;
        const self: *Binding = @ptrCast(@alignCast(context));
        if (self.host.services.show_status) |show| show(self.host.services.status_context, label);
    }

    fn hideSelectorCallback(context: *anyopaque) void {
        const self: *Binding = @ptrCast(@alignCast(context));
        if (self.host.services.hide_status) |hide| hide(self.host.services.status_context);
    }

    fn undoCallback(_: *anyopaque, model: *TextModel) anyerror!void {
        try model.undo();
    }

    // ─── workspace edit application ────────────────────────────────────────

    const ApplyRequest = struct {
        allocator: Allocator,
        binding: *Binding,
        callback: post_edit.ApplyCallback,
        completed: bool = false,
        bulk_handle: ?IDisposable = null,

        fn complete(context: *anyopaque, result: anyerror!bulk_edit.IBulkEditResult) void {
            const self: *ApplyRequest = @ptrCast(@alignCast(context));
            self.completed = true;
            self.callback.complete(self.callback.context, result);
        }
    };

    fn applyWorkspaceEditCallback(
        context: *anyopaque,
        edit: languages.WorkspaceEdit,
        token: @import("../vs/base/common/cancellation.zig").CancellationToken,
        callback: post_edit.ApplyCallback,
    ) anyerror!?IDisposable {
        const self: *Binding = @ptrCast(@alignCast(context));
        const request = try self.allocator.create(ApplyRequest);
        request.* = .{ .allocator = self.allocator, .binding = self, .callback = callback };
        const handle = self.host.services.bulk_edit.apply(
            edit,
            .{ .editor = self.editor, .token = token },
            .{ .context = request, .complete = ApplyRequest.complete },
        ) catch |err| {
            self.allocator.destroy(request);
            return err;
        };
        request.bulk_handle = handle;
        if (request.completed) {
            // Synchronous application: the controller only accepts a handle
            // for work that is still in flight.
            self.allocator.destroy(request);
            return null;
        }
        const holder = try self.allocator.create(ApplyHandle);
        holder.* = .{ .request = request };
        return IDisposable.from(ApplyHandle, holder, ApplyHandle.dispose);
    }

    const ApplyHandle = struct {
        request: *ApplyRequest,

        fn dispose(self: *ApplyHandle) void {
            const request = self.request;
            const allocator = request.allocator;
            if (!request.completed) {
                if (request.bulk_handle) |handle| handle.dispose();
            }
            allocator.destroy(request);
            allocator.destroy(self);
        }
    };

    // ─── editor state watchers ─────────────────────────────────────────────

    const Watch = struct {
        allocator: Allocator,
        binding: *Binding,
        listener: post_edit.StateListener,
        content_id: ?usize = null,
        cursor_id: ?usize = null,

        fn contentChanged(_: model_events.InternalModelContentChangeEvent, self: *Watch) anyerror!void {
            self.listener.changed(self.listener.context);
        }

        fn cursorChanged(_: cursor_events.ICursorPositionChangedEvent, self: *Watch) anyerror!void {
            self.listener.changed(self.listener.context);
        }

        fn dispose(self: *Watch) void {
            if (self.binding.editor.getModel()) |model| {
                if (self.content_id) |id| model.removeDidChangeContentListener(id);
            }
            if (self.cursor_id) |id| self.binding.editor.on_did_change_cursor_position.unlisten(id);
            const allocator = self.allocator;
            allocator.destroy(self);
        }
    };

    fn watchEditorStateCallback(context: *anyopaque, listener: post_edit.StateListener) anyerror!IDisposable {
        return addWatch(context, listener, true);
    }

    fn watchModelContentCallback(context: *anyopaque, listener: post_edit.StateListener) anyerror!IDisposable {
        return addWatch(context, listener, false);
    }

    fn addWatch(context: *anyopaque, listener: post_edit.StateListener, include_cursor: bool) anyerror!IDisposable {
        const self: *Binding = @ptrCast(@alignCast(context));
        const model = self.editor.getModel() orelse return error.NoModel;
        const watch = try self.allocator.create(Watch);
        watch.* = .{ .allocator = self.allocator, .binding = self, .listener = listener };
        errdefer self.allocator.destroy(watch);
        watch.content_id = try model.onDidChangeContentWithContextId(watch, Watch.contentChanged);
        errdefer if (watch.content_id) |id| model.removeDidChangeContentListener(id);
        if (include_cursor) {
            watch.cursor_id = try self.editor.on_did_change_cursor_position.listen(watch, Watch.cursorChanged);
        }
        return IDisposable.from(Watch, watch, Watch.dispose);
    }
};
