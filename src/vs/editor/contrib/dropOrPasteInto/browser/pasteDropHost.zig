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

const clipboard_mod = @import("../../../../platform/clipboard/common/clipboardService.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const IConfigurationService = configuration.IConfigurationService;
const code_editors = @import("../../../browser/services/codeEditorService.zig");
const bulk_edit = @import("../../../browser/services/bulkEditService.zig");
const lifecycle = @import("../../../../base/common/lifecycle.zig");
const IDisposable = lifecycle.IDisposable;
const data_transfer = @import("../../../../base/common/dataTransfer.zig");
const mime = @import("../../../../base/common/mime.zig");
const languages = @import("../../../common/languages.zig");
const features = @import("../../../common/services/languageFeatures.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const cursor_events = @import("../../../common/cursorEvents.zig");
const model_events = @import("../../../common/textModelEvents.zig");
const editor_mod = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const controller_mod = @import("./copyPasteController.zig");
const drop_mod = @import("./dropIntoEditorController.zig");
const post_edit = @import("./postEditWidget.zig");
const quick_input_mod = @import("../../../../platform/quickinput/common/quickInput.zig");
const platform_commands = @import("../../../../platform/commands/common/commands.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;

/// Workbench services the host binds to. `bulk_edit` applies provider
/// workspace edits; `configuration` supplies the `editor.pasteAs.*`,
/// `editor.dropIntoEditor.*` and clipboard options.
pub const Services = struct {
    io: Io,
    clipboard: clipboard_mod.IClipboardService,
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
    /// Window quick-pick service used for the post-paste/drop variant picker.
    /// When absent (bare test host) the picker completes as "no selection".
    quick_input: ?quick_input_mod.IQuickInputService = null,
};

pub const PasteDropHost = struct {
    allocator: Allocator,
    services: Services,
    shared: controller_mod.CopyPasteControllerShared,
    bindings: std.ArrayList(*Binding),
    editor_added: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    pub fn init(allocator: Allocator, services: Services) !*PasteDropHost {
        const self = try allocator.create(PasteDropHost);
        self.* = .{
            .allocator = allocator,
            .services = services,
            .shared = controller_mod.CopyPasteControllerShared.init(allocator),
            .bindings = .empty,
        };
        return self;
    }

    /// CopyPasteController is eager in copyPasteContribution.ts. Terminal
    /// services may start later, so also bind controls restored before them.
    pub fn bindEditors(self: *PasteDropHost, editors: code_editors.ICodeEditorService) !void {
        if (editors.on_code_editor_add) |added| self.editor_added = try added.listenDisposable(self, onEditorAdd);
        for (editors.listCodeEditors()) |control| try onEditorAdd(control, self);
    }

    fn onEditorAdd(control: @import("../../../browser/editorBrowser.zig").ICodeEditor, self: *PasteDropHost) !void {
        const editor = Editor.fromInterface(control) orelse return;
        try self.attach(editor);
    }

    pub fn deinit(self: *PasteDropHost) void {
        if (self.editor_added) |listener| listener.dispose();
        while (self.bindings.items.len > 0) {
            const binding = self.bindings.pop().?;
            binding.destroy();
        }
        self.bindings.deinit(self.allocator);
        self.shared.deinit();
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

    /// Attaches native services to the editor-owned controllers. Idempotent: the workbench calls
    /// this for freshly created, restored and refreshed editors.
    pub fn attach(self: *PasteDropHost, editor: *Editor) !void {
        if (self.findBinding(editor) != null or editor.paste_drop_boundary != null) return;
        const binding = try Binding.create(self, editor);
        errdefer binding.destroy();
        try self.bindings.append(self.allocator, binding);
        errdefer self.removeBinding(binding);
        binding.dispose_listener = try editor.on_will_dispose.listen(binding, Binding.onEditorWillDispose);
        try editor.attachPasteDropBoundary(.{ .context = binding, .paste = Binding.boundaryPaste });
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
        if (!editor.hasTextFocus() or editor.isReadOnly() or self.findBinding(editor) == null) return false;
        const text = (self.services.clipboard.readEditorText() orelse return false).text;
        // Like TextAreaEditContextInput.onWillPaste, an unhandled event
        // continues to the editor's default text insertion.
        try editor.pasteText(text);
        return true;
    }

    /// Copy/cut command (`editor.action.clipboardCopyAction` /
    /// `editor.action.clipboardCutAction`). The plain text is written first,
    /// then the controller writes the copy metadata for the same text.
    pub fn copy(self: *PasteDropHost, editor: *Editor, cut: bool) !void {
        _ = self.findBinding(editor) orelse return;
        if (!editor.hasTextFocus() or (cut and editor.isReadOnly())) return;
        const empty_selection_clipboard = if (self.services.configuration) |config|
            config.getBool("editor.emptySelectionClipboard", true)
        else
            true;
        if (!empty_selection_clipboard and editor.getSelection().isEmpty()) return;
        var data = try editor.getDataToCopy(self.allocator, empty_selection_clipboard);
        defer data.deinit();
        try self.services.clipboard.writeText(data.text);
        const emitter = if (cut) &editor.on_will_cut else &editor.on_will_copy;
        try emitter.fire(.{
            .source_ranges = data.source_ranges,
            .is_from_empty_selection = data.is_from_empty_selection,
            .is_block = data.is_block,
        });
        if (cut) try editor.cutSelection(empty_selection_clipboard) else editor.flashRanges(data.source_ranges);
    }

    pub fn changePasteType(self: *PasteDropHost, editor: *Editor) void {
        _ = self.findBinding(editor) orelse return;
        const controller = editor.getContribution(controller_mod.CopyPasteController) orelse return;
        if (controller.session) |*s| s.changePasteType();
    }

    pub fn changeDropType(self: *PasteDropHost, editor: *Editor) void {
        _ = self.findBinding(editor) orelse return;
        const controller = editor.getContribution(drop_mod.DropIntoEditorController) orelse return;
        if (controller.session) |*s| s.changeDropType();
    }

    pub fn selectPasteEdit(self: *PasteDropHost, editor: *Editor, index: usize) void {
        _ = self.findBinding(editor) orelse return;
        const controller = editor.getContribution(controller_mod.CopyPasteController) orelse return;
        if (controller.session) |*s| s.selectPasteEdit(index);
    }

    pub fn selectDropEdit(self: *PasteDropHost, editor: *Editor, index: usize) void {
        _ = self.findBinding(editor) orelse return;
        const controller = editor.getContribution(drop_mod.DropIntoEditorController) orelse return;
        if (controller.session) |*s| s.selectDropEdit(index);
    }

    pub fn finishedPaste(self: *PasteDropHost, editor: *Editor) ?bool {
        _ = self.findBinding(editor) orelse return true;
        const controller = editor.getContribution(controller_mod.CopyPasteController) orelse return true;
        if (controller.session) |*s| return s.finishedPaste();
        return true;
    }

    pub fn finishedDrop(self: *PasteDropHost, editor: *Editor) ?bool {
        _ = self.findBinding(editor) orelse return true;
        const controller = editor.getContribution(drop_mod.DropIntoEditorController) orelse return true;
        if (controller.session) |*s| return s.finishedDrop();
        return true;
    }

    /// Host entry point for a `text/uri-list` or `text/plain` drop. The
    /// terminal has no OS drag source yet, so tests and a future drag adapter
    /// call this with a `VSDataTransfer`.
    pub fn dropAt(self: *PasteDropHost, editor: *Editor, position: Position, transfer: *const data_transfer.VSDataTransfer) void {
        _ = self.findBinding(editor) orelse return;
        editor.onBeforeInteractionEvent();
        editor.on_drop_into_editor.fire(.{ .position = position, .transfer = transfer }) catch {};
    }
};

/// One editor's controller/host context. The controller host callbacks use the
/// binding itself as their opaque context, so the pointer stays stable for the
/// lifetime of the editor view.
pub const Binding = struct {
    allocator: Allocator,
    host: *PasteDropHost,
    editor: *Editor,
    dispose_listener: usize = 0,
    preferences_arena: std.heap.ArenaAllocator,
    picker_session: ?*PickerSession = null,
    disposed: bool = false,

    pub fn get(editor: *Editor) ?*Binding {
        const boundary = editor.paste_drop_boundary orelse return null;
        if (boundary.paste != boundaryPaste) return null;
        return @ptrCast(@alignCast(boundary.context));
    }

    fn create(host: *PasteDropHost, editor: *Editor) !*Binding {
        const allocator = host.allocator;
        const self = try allocator.create(Binding);
        errdefer allocator.destroy(self);
        var preferences_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer preferences_arena.deinit();
        self.* = .{
            .allocator = allocator,
            .host = host,
            .editor = editor,
            .preferences_arena = preferences_arena,
        };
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
        self.editor.onBeforeInteractionEvent();
        try self.editor.on_will_paste.fire(&event);
        return event.handled;
    }

    // ─── PasteEditorHost ───────────────────────────────────────────────────

    pub fn pasteEditorHost(self: *Binding) controller_mod.PasteEditorHost {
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
        return self.editor.hasTextFocus();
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
        try self.editor.insertPasteWithMode(payload.text, payload.mode);
    }

    fn executeCommandCallback(context: *anyopaque, command_id: []const u8) anyerror!void {
        const self: *Binding = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, command_id, "editor.action.clipboardPasteAction")) {
            const value = self.host.services.clipboard.readEditorText();
            _ = try self.pasteFromTransfer(if (value) |clip| clip.text else "");
            return;
        }
        if (std.mem.eql(u8, command_id, controller_mod.changePasteTypeCommandId)) {
            self.host.changePasteType(self.editor);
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

    pub fn dropEditorHost(self: *Binding) drop_mod.DropEditorHost {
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
        token: @import("../../../../base/common/cancellation.zig").CancellationToken,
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

/// Owns the optional window PasteDropHost together with clipboard command
/// fallbacks and editor command dispatch so the workbench window does not
/// hardcode copy/cut/paste/drop action routing.
pub const CommandController = struct {
    host: ?*PasteDropHost = null,
    copy_fallback: ?platform_commands.Command = null,
    cut_fallback: ?platform_commands.Command = null,
    paste_fallback: ?platform_commands.Command = null,
    editors: ?code_editors.ICodeEditorService = null,

    pub const Options = struct {
        allocator: Allocator,
        io: Io,
        language: features.ILanguageFeaturesService,
        context: *anyopaque,
        notify: *const fn (*anyopaque, []const u8) void,
        show_status: *const fn (*anyopaque, []const u8) void,
        hide_status: *const fn (*anyopaque) void,
    };

    /// Bind restored controls first. Keep the host private until every
    /// existing control has its paste and drop contributions.
    pub fn activate(accessor: ServicesAccessor, self: *CommandController, options: Options) !void {
        const editors = try accessor.get(code_editors.code_editor_service_id);
        const host = try PasteDropHost.init(options.allocator, .{
            .io = options.io,
            .clipboard = (try accessor.get(clipboard_mod.clipboard_service_id)).*,
            .language_features = options.language,
            .bulk_edit = (try accessor.get(bulk_edit.bulk_edit_service_id)).*,
            .configuration = (try accessor.get(configuration.configuration_service_id)).*,
            .quick_input = (try accessor.get(quick_input_mod.quick_input_service_id)).*,
            .notify_context = options.context,
            .notify = options.notify,
            .status_context = options.context,
            .show_status = options.show_status,
            .hide_status = options.hide_status,
        });
        errdefer {
            host.deinit();
            options.allocator.destroy(host);
        }
        try host.bindEditors(editors.*);
        self.editors = editors.*;
        self.host = host;
    }

    pub fn deinit(self: *CommandController) void {
        if (self.host) |paste_drop| {
            paste_drop.deinit();
            paste_drop.allocator.destroy(paste_drop);
            self.editors = null;
            self.host = null;
        }
    }

    pub fn tryExecuteEditorCommand(self: *const CommandController, editor: *Editor, command_id: []const u8) !bool {
        const paste_drop = self.host orelse return false;
        if (std.mem.eql(u8, command_id, "editor.action.clipboardCopyAction")) {
            try paste_drop.copy(editor, false);
            return true;
        }
        if (std.mem.eql(u8, command_id, "editor.action.clipboardCutAction")) {
            try paste_drop.copy(editor, true);
            return true;
        }
        if (std.mem.eql(u8, command_id, "editor.action.clipboardPasteAction")) {
            _ = try paste_drop.pasteFromClipboard(editor);
            return true;
        }
        if (std.mem.eql(u8, command_id, controller_mod.changePasteTypeCommandId)) {
            paste_drop.changePasteType(editor);
            return true;
        }
        if (std.mem.eql(u8, command_id, drop_mod.changeDropTypeCommandId)) {
            paste_drop.changeDropType(editor);
            return true;
        }
        return false;
    }

    pub fn overrideClipboardCommands(self: *CommandController, registry: *platform_commands.CommandRegistry) !void {
        try overrideOne(registry, "editor.action.clipboardCopyAction", self, runCopyAction, &self.copy_fallback);
        try overrideOne(registry, "editor.action.clipboardCutAction", self, runCutAction, &self.cut_fallback);
        try overrideOne(registry, "editor.action.clipboardPasteAction", self, runPasteAction, &self.paste_fallback);
    }

    pub fn actionDescriptors(self: *CommandController) [2]Action2 {
        return .{
            .{
                .command = .{ .id = controller_mod.changePasteTypeCommandId, .title = "Show Paste Options..." },
                .f1 = true,
                .context = self,
                .run_fn = runChangePasteTypeAction,
            },
            .{
                .command = .{ .id = drop_mod.changeDropTypeCommandId, .title = "Show Drop Options..." },
                .f1 = true,
                .context = self,
                .run_fn = runChangeDropTypeAction,
            },
        };
    }

    fn overrideOne(
        registry: *platform_commands.CommandRegistry,
        id: []const u8,
        self: *CommandController,
        run: *const fn (*anyopaque) anyerror!void,
        fallback: *?platform_commands.Command,
    ) !void {
        if (fallback.* == null) fallback.* = registry.get(id);
        try registry.register(.{ .id = id, .context = self, .run = run });
    }

    fn focusedEditor(self: *const CommandController) ?*Editor {
        const editors = self.editors orelse return null;
        return Editor.fromInterface(editors.getFocusedCodeEditor());
    }

    // EditorCommand resolves the active control if a widget has focus.
    fn targetEditor(self: *const CommandController) ?*Editor {
        const editors = self.editors orelse return null;
        return self.focusedEditor() orelse Editor.fromInterface(editors.getActiveCodeEditor());
    }

    fn runCopyAction(context: *anyopaque) anyerror!void {
        const self: *CommandController = @ptrCast(@alignCast(context));
        if (self.host) |paste_drop| {
            const editor = self.focusedEditor() orelse return;
            return paste_drop.copy(editor, false);
        }
        if (self.copy_fallback) |command| try command.execute();
    }

    fn runCutAction(context: *anyopaque) anyerror!void {
        const self: *CommandController = @ptrCast(@alignCast(context));
        if (self.host) |paste_drop| {
            const editor = self.focusedEditor() orelse return;
            return paste_drop.copy(editor, true);
        }
        if (self.cut_fallback) |command| try command.execute();
    }

    fn runPasteAction(context: *anyopaque) anyerror!void {
        const self: *CommandController = @ptrCast(@alignCast(context));
        if (self.host) |paste_drop| {
            const editor = self.focusedEditor() orelse return;
            _ = try paste_drop.pasteFromClipboard(editor);
            return;
        }
        if (self.paste_fallback) |command| try command.execute();
    }

    fn runChangePasteTypeAction(context: *anyopaque, _: ServicesAccessor) anyerror!void {
        const self: *CommandController = @ptrCast(@alignCast(context));
        const paste_drop = self.host orelse return;
        const editor = self.targetEditor() orelse return;
        paste_drop.changePasteType(editor);
    }

    fn runChangeDropTypeAction(context: *anyopaque, _: ServicesAccessor) anyerror!void {
        const self: *CommandController = @ptrCast(@alignCast(context));
        const paste_drop = self.host orelse return;
        const editor = self.targetEditor() orelse return;
        paste_drop.changeDropType(editor);
    }
};
