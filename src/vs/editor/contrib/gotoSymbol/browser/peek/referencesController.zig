// Port of `src/vs/editor/contrib/gotoSymbol/browser/peek/referencesController.ts`.
// The controller owns the reference peek widget, its model, reader layout
// persistence and the editor commands that drive tree/preview focus and
// navigation. Services are resolved from the editor's instantiation services,
// matching the explicit terminal dependency boundary.
const std = @import("std");
const ui = @import("ui");
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ViewBinding = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const IEditorView = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const editor_service = @import("../../../../browser/services/codeEditorService.zig");
const resolver = @import("../../../../common/services/resolverService.zig");
const label_mod = @import("../../../../../platform/label/common/label.zig");
const configuration_mod = @import("../../../../../platform/configuration/common/configuration.zig");
const storage_mod = @import("../../../../../platform/storage/common/storage.zig");
const contextkey = @import("../../../../../platform/contextkey/common/contextkey.zig");
const instantiation = @import("../../../../../platform/instantiation/common/instantiation.zig");
const uri_util = @import("../../../../../base/common/stdUri.zig");
const browser = @import("../../../../browser/editorBrowser.zig");
const SignalSubscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const input = ui.input;
const references_model = @import("../referencesModel.zig");
const ReferencesModel = references_model.ReferencesModel;
const OneReference = references_model.OneReference;
const reference_widget = @import("referencesWidget.zig");
const ReferenceWidget = reference_widget.ReferenceWidget;
const LayoutData = reference_widget.LayoutData;
const SelectionEvent = reference_widget.SelectionEvent;
const Services = reference_widget.Services;

const LAYOUT_STORAGE_KEY = "peekViewLayout";

const ResolvedServices = struct {
    text_model: ?resolver.ITextModelService = null,
    labels: ?label_mod.ILabelService = null,
    configuration: ?configuration_mod.IConfigurationService = null,
    storage: ?storage_mod.IStorageService = null,
    context_keys: ?contextkey.IContextKeyService = null,
    editors: ?editor_service.ICodeEditorService = null,
};

fn resolveServices(accessor: instantiation.ServicesAccessor) !ResolvedServices {
    var result = ResolvedServices{};
    if (accessor.get(resolver.text_model_service_id)) |value| result.text_model = value.* else |_| {}
    if (accessor.get(label_mod.label_service_id)) |value| result.labels = value.* else |_| {}
    if (accessor.get(configuration_mod.configuration_service_id)) |value| result.configuration = value.* else |_| {}
    if (accessor.get(storage_mod.storage_service_id)) |value| result.storage = value.* else |_| {}
    if (accessor.get(contextkey.context_key_service_id)) |value| result.context_keys = value.* else |_| {}
    if (accessor.get(editor_service.code_editor_service_id)) |value| result.editors = value.* else |_| {}
    return result;
}

const FocusRestore = enum { none, preview, editor };
const PendingGoto = struct {
    range: Range,
    restore: FocusRestore = .none,
};

pub const ReferencesController = struct {
    pub const ID = "editor.contrib.referencesController";
    const Self = @This();
    editor: *Editor,
    widget: ?*ReferenceWidget = null,
    model: ?*ReferencesModel = null,
    peek_mode: bool = true,
    ignore_model_change_event: bool = false,
    request_id_pool: u64 = 0,
    services: ResolvedServices = .{},
    pending_goto: ?PendingGoto = null,
    model_change_listener: ?@import("../../../../../base/common/event.zig").SignalSubscription = null,
    language_listener: ?@import("../../../../../base/common/event.zig").SignalSubscription = null,
    selection_listener: ?SignalSubscription = null,
    key_listener: ?usize = null,
    mouse_listener: ?usize = null,

    pub fn create(editor: *Editor) !*Self {
        const self = try editor.allocator.create(Self);
        self.* = .{ .editor = editor };
        return self;
    }

    pub fn dispose(self: *Self) void {
        self.closeWidget(false);
        self.editor.allocator.destroy(self);
    }

    /// Compatibility helper for direct callers of the previous terminal peek:
    /// builds a references model and opens the real reference widget.
    pub fn show(self: *Self, links: []const @import("../../../../common/languages.zig").LocationLink, anchor: Position, title: []const u8) void {
        const model = ReferencesModel.init(self.editor.allocator, links, title) catch return;
        const range = Range.init(anchor.lineNumber, anchor.column, anchor.lineNumber, anchor.column);
        self.toggleWidget(range, model, true);
    }

    pub fn dismiss(self: *Self) void {
        self.closeWidget(true);
    }

    pub fn getFocusedReference(self: *const Self) ?*const OneReference {
        const widget = self.widget orelse return null;
        return widget.focusedReference();
    }

    fn resolveEditorServices(self: *Self) ResolvedServices {
        const services = self.editor.contribution_services orelse return .{};
        return services.invokeFunction(resolveServices, .{}) catch .{};
    }

    fn stablePeek(self: *const Self) bool {
        const configuration = self.services.configuration orelse return false;
        if (configuration.getValue("editor.stablePeek")) |value| return switch (value.*) {
            .bool => |flag| flag,
            else => false,
        };
        return false;
    }

    fn peekWidgetDefaultFocus(self: *const Self) []const u8 {
        const configuration = self.services.configuration orelse return "tree";
        return configuration.getString("editor.peekWidgetDefaultFocus") orelse "tree";
    }

    pub fn toggleWidget(self: *Self, range: Range, model: *ReferencesModel, peek_mode: bool) void {
        const previous_position = if (self.widget) |widget| widget.position() else null;
        self.closeWidget(previous_position != null);
        if (previous_position) |position| {
            var pos = position;
            if (range.containsPosition(&pos)) {
                model.deinit();
                return;
            }
        }
        const view = ViewBinding.currentView(self.editor) orelse {
            model.deinit();
            return;
        };
        self.services = self.resolveEditorServices();
        self.peek_mode = peek_mode;
        self.editor.setReferenceSearchVisible(true);
        self.request_id_pool += 1;

        if (self.model_change_listener == null) {
            self.model_change_listener = self.editor.on_did_change_model.listenSignal(self, onModelChanged) catch null;
        }
        if (self.language_listener == null) {
            self.language_listener = self.editor.on_did_change_model_language.listenSignal(self, onLanguageChanged) catch null;
        }
        if (self.key_listener == null) {
            self.key_listener = self.editor.on_did_key_down.listen(self, onEditorKey) catch null;
        }
        if (self.mouse_listener == null) {
            self.mouse_listener = self.editor.on_did_mouse_event.listen(self, onEditorMouse) catch null;
        }

        var layout_data = LayoutData{};
        if (self.services.storage) |storage| {
            if (storage.get(LAYOUT_STORAGE_KEY, .profile, null)) |raw| {
                layout_data = LayoutData.fromJSON(raw);
            }
        }
        const host: reference_widget.Host = .{ .context = self, .request_close = onWidgetCloseRequested };
        const services: Services = .{
            .text_model = self.services.text_model,
            .labels = self.services.labels,
            .configuration = self.services.configuration,
            .context_keys = self.services.context_keys,
        };
        const widget = ReferenceWidget.create(self.editor.allocator, self.editor, view, services, host, layout_data) catch |err| {
            std.log.scoped(.references).warn("Cannot create reference widget: {s}", .{@errorName(err)});
            model.deinit();
            self.clearListeners();
            self.editor.setReferenceSearchVisible(false);
            return;
        };
        self.widget = widget;
        self.model = model;
        widget.setTitle("Loading...", "");
        widget.show(range);
        self.selection_listener = widget.on_did_select_reference.listenDisposable(self, onDidSelectReference) catch null;
        self.showModelInWidget(model, range);
    }

    fn showModelInWidget(self: *Self, model: *ReferencesModel, range: Range) void {
        const widget = self.widget orelse return;
        widget.setModel(model);
        if (model.isEmpty()) {
            widget.setTitle("", "");
            widget.setMetaTitle("");
            return;
        }
        var meta_arena = std.heap.ArenaAllocator.init(self.editor.allocator);
        defer meta_arena.deinit();
        const meta = std.fmt.allocPrint(meta_arena.allocator(), "{s} ({d})", .{ model.title, model.references.len }) catch "";
        widget.setMetaTitle(meta);
        const current_key = uri_util.resourceKey(meta_arena.allocator(), self.editor.model.uri()) catch null;
        if (current_key) |key| {
            if (model.nearestReference(key, range.getStartPosition())) |selection| {
                widget.setSelection(selection);
            }
        }
        if (std.mem.eql(u8, self.peekWidgetDefaultFocus(), "editor")) {
            widget.focusOnPreviewEditor();
        }
    }

    fn onWidgetCloseRequested(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.closeWidget(true);
    }

    fn clearListeners(self: *Self) void {
        if (self.model_change_listener) |listener| listener.dispose();
        self.model_change_listener = null;
        if (self.language_listener) |listener| listener.dispose();
        self.language_listener = null;
        if (self.selection_listener) |listener| listener.dispose();
        self.selection_listener = null;
        if (self.key_listener) |id| self.editor.on_did_key_down.unlisten(id);
        self.key_listener = null;
        if (self.mouse_listener) |id| self.editor.on_did_mouse_event.unlisten(id);
        self.mouse_listener = null;
    }

    pub fn closeWidget(self: *Self, focus_editor: bool) void {
        if (self.widget) |widget| {
            if (self.services.storage) |storage| {
                if (widget.layoutDataJSON()) |json| {
                    defer self.editor.allocator.free(json);
                    storage.store(LAYOUT_STORAGE_KEY, .{ .string = json }, .profile, .machine) catch {};
                } else |_| {}
            }
            self.clearListeners();
            widget.deinit();
            self.widget = null;
        } else {
            self.clearListeners();
        }
        if (self.model) |model| {
            model.deinit();
            self.model = null;
        }
        self.editor.setReferenceSearchVisible(false);
        self.ignore_model_change_event = false;
        self.pending_goto = null;
        self.request_id_pool += 1;
        if (focus_editor) self.focusOuterEditor();
    }

    fn focusOuterEditor(self: *Self) void {
        if (ViewBinding.get(self.editor)) |binding| {
            if (binding.focused_embedded != null) binding.setEmbeddedFocus(null);
        }
        if (ViewBinding.currentView(self.editor)) |view| view.focusEditor();
    }

    fn onModelChanged(self: *Self) !void {
        if (self.widget == null) return;
        if (!self.ignore_model_change_event) self.closeWidget(true);
    }

    fn onLanguageChanged(self: *Self) !void {
        if (self.widget == null) return;
        self.closeWidget(true);
    }

    const EventLocation = struct { uri: []const u8, range: Range };

    fn locationForEvent(self: *Self, event: SelectionEvent) ?EventLocation {
        _ = self;
        if (event.location) |location| return .{ .uri = location.uri, .range = location.range };
        if (event.element) |reference| return .{ .uri = reference.uri(), .range = reference.range() };
        return null;
    }

    fn onDidSelectReference(event: SelectionEvent, self: *Self) !void {
        const location = self.locationForEvent(event) orelse return;
        switch (event.kind) {
            .show => {},
            .open => {
                if (event.source != .editor or !self.stablePeek()) {
                    self.openReferenceLocation(location.uri, location.range, false, false);
                }
            },
            .side => self.openReferenceLocation(location.uri, location.range, true, false),
            .goto => {
                if (self.peek_mode) {
                    self.gotoReferenceLocation(location.uri, location.range, true, .none);
                } else {
                    self.openReferenceLocation(location.uri, location.range, false, true);
                }
            },
        }
    }

    fn openReferenceLocation(self: *Self, uri_text: []const u8, range: Range, side_by_side: bool, pinned: bool) void {
        const uri_owned = self.editor.allocator.dupe(u8, uri_text) catch return;
        defer self.editor.allocator.free(uri_owned);
        if (!side_by_side) self.closeWidget(true);
        const editors = self.services.editors orelse self.resolveEditorServices().editors orelse return;
        openReferenceUri(editors, uri_owned, range, side_by_side, pinned) catch |err| {
            std.log.scoped(.references).warn("Cannot open reference: {s}", .{@errorName(err)});
        };
    }

    fn openReferenceUri(editors: editor_service.ICodeEditorService, uri_text: []const u8, range: Range, side_by_side: bool, pinned: bool) !void {
        try editors.openCodeEditor(.{
            .resource = try std.Uri.parse(uri_text),
            .selection = range,
            .selection_source = .JUMP,
            .side_by_side = side_by_side,
            .pinned = pinned,
        });
    }

    fn gotoReferenceLocation(self: *Self, uri_text: []const u8, range: Range, pinned: bool, restore: FocusRestore) void {
        const collapsed = range.collapseToStart();
        if (self.widget) |widget| widget.hide();
        self.ignore_model_change_event = true;
        self.pending_goto = .{ .range = collapsed, .restore = restore };
        const editors = self.services.editors orelse self.resolveEditorServices().editors orelse {
            self.ignore_model_change_event = false;
            self.pending_goto = null;
            return;
        };
        editors.openCodeEditor(.{
            .resource = std.Uri.parse(uri_text) catch {
                self.ignore_model_change_event = false;
                self.pending_goto = null;
                return;
            },
            .selection = collapsed,
            .selection_source = .JUMP,
            .pinned = pinned,
            .on_opened = .{ .context = self, .run = onGotoOpened },
        }) catch |err| {
            self.ignore_model_change_event = false;
            self.pending_goto = null;
            std.log.scoped(.references).warn("Cannot open reference: {s}", .{@errorName(err)});
            self.closeWidget(true);
        };
    }

    fn onGotoOpened(context: ?*anyopaque, control: browser.ICodeEditor) void {
        const self: *Self = @ptrCast(@alignCast(context orelse return));
        const pending = self.pending_goto orelse return;
        self.pending_goto = null;
        self.ignore_model_change_event = false;
        const opened = Editor.fromInterface(control) orelse {
            self.closeWidget(true);
            return;
        };
        const widget = self.widget orelse return;
        if (opened == self.editor) {
            widget.show(pending.range);
            widget.focusOnReferenceTree();
            switch (pending.restore) {
                .preview => widget.focusOnPreviewEditor(),
                .editor => self.focusOuterEditor(),
                .none => {},
            }
            return;
        }
        const other = opened.getContribution(ReferencesController) orelse {
            self.closeWidget(true);
            return;
        };
        const model = self.model orelse {
            self.closeWidget(true);
            return;
        };
        const cloned = model.clone() catch {
            self.closeWidget(true);
            return;
        };
        const peek_mode = self.peek_mode;
        self.closeWidget(false);
        if (ViewBinding.get(opened)) |binding| {
            if (binding.focused_embedded != null) binding.setEmbeddedFocus(null);
        }
        if (ViewBinding.currentView(opened)) |view| view.focusEditor();
        other.toggleWidget(pending.range, cloned, peek_mode);
    }

    pub fn changeFocusBetweenPreviewAndReferences(self: *Self) void {
        const widget = self.widget orelse return;
        if (widget.isPreviewEditorFocused()) {
            widget.focusOnReferenceTree();
        } else {
            widget.focusOnPreviewEditor();
        }
    }

    pub fn goToNextOrPreviousReference(self: *Self, forward: bool) void {
        if (!self.editor.hasModel()) return;
        const model = self.model orelse return;
        const widget = self.widget orelse return;
        const current_position = widget.position() orelse return;
        const key = uri_util.resourceKey(self.editor.allocator, self.editor.model.uri()) catch return;
        defer self.editor.allocator.free(key);
        const source = model.nearestReference(key, current_position) orelse return;
        const target = model.nextOrPreviousReference(source, forward);
        const preview_focus = widget.isPreviewEditorFocused();
        const editor_focus = !preview_focus and !widget.hasTreeFocus() and self.editor.hasTextFocus();
        widget.setSelection(target);
        const target_range = target.range();
        const restore: FocusRestore = if (editor_focus) .editor else if (preview_focus) .preview else .none;
        self.gotoReferenceLocation(target.uri(), target_range, false, restore);
    }

    pub fn revealReference(self: *Self, reference: *const OneReference) void {
        if (!self.editor.hasModel() or self.model == null) return;
        const widget = self.widget orelse return;
        widget.revealReference(reference);
    }

    pub fn openSelected(self: *Self) void {
        const reference = self.getFocusedReference() orelse return;
        self.openReferenceLocation(reference.uri(), reference.range(), false, true);
    }

    pub fn openSelectedToSide(self: *Self) void {
        const reference = self.getFocusedReference() orelse return;
        self.openReferenceLocation(reference.uri(), reference.range(), true, true);
    }

    pub fn closeReferenceSearch(self: *Self) void {
        self.closeWidget(true);
    }

    fn handleShortcut(self: *Self, event: *input.KeyEvent, widget: *ReferenceWidget) bool {
        const no_ctrl_alt = !event.mods.ctrl and !event.mods.alt;
        if (event.key == .f4 and no_ctrl_alt) {
            self.goToNextOrPreviousReference(!event.mods.shift);
            return true;
        }
        if (event.key == .f12 and no_ctrl_alt) {
            self.goToNextOrPreviousReference(!event.mods.shift);
            return true;
        }
        if (event.key == .escape and no_ctrl_alt and !self.stablePeek()) {
            self.closeWidget(true);
            return true;
        }
        if (event.key == .enter and event.mods.ctrl and !event.mods.alt and widget.hasTreeFocus()) {
            self.openSelectedToSide();
            return true;
        }
        return false;
    }

    fn onEditorKey(event: *input.KeyEvent, self: *Self) !void {
        const widget = self.widget orelse return;
        if (event.default_prevented) return;
        if (self.handleShortcut(event, widget)) {
            event.preventDefault();
            event.stopPropagation();
            return;
        }
        const preview_focused = widget.isPreviewEditorFocused();
        if (preview_focused) {
            if (event.mods.ctrl or event.mods.alt) {
                const is_copy = event.mods.ctrl and !event.mods.alt and switch (event.key) {
                    .char => |ch| ch == 'c' or ch == 'x' or ch == 'v' or ch == 'a',
                    else => false,
                };
                if (is_copy) {
                    widget.preview.handleKey(event);
                    event.preventDefault();
                }
                return;
            }
            widget.preview.handleKey(event);
            event.preventDefault();
            return;
        }
        if (event.mods.ctrl or event.mods.alt) return;
        _ = widget.handleTreeKey(event);
        event.preventDefault();
    }

    fn onEditorMouse(event: browser.EditorMouseEvent, self: *Self) !void {
        const widget = self.widget orelse return;
        const mouse = event.event;
        if (mouse.default_prevented) return;
        if (mouse.kind == .down and mouse.button != .left) return;
        const delivered = mouse.current_target != null;
        if (widget.mouseEventAt(mouse, delivered)) {
            mouse.preventDefault();
        }
    }

    pub fn fromEditor(editor: *Editor) ?*ReferencesController {
        return editor.getContribution(ReferencesController);
    }

    pub fn outerEditor(editors: editor_service.ICodeEditorService) ?*Editor {
        const focused = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor();
        var editor = Editor.fromInterface(focused) orelse return null;
        while (editor.embedded_parent) |parent| editor = parent;
        return editor;
    }
};
