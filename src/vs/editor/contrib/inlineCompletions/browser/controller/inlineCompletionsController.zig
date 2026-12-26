// Port of src/vs/editor/contrib/inlineCompletions/browser/controller/inlineCompletionsController.ts.
// The terminal view supplies ghost text and the extension host supplies RPC.
// A window task runs after cursor updates. Each widget owns its own requests.
// Escape can cancel an in-flight terminal RPC before any ghost text exists.
// Visible suggestions use the registered editor bindings instead.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const view = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig");
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const TextReplacement = @import("../../../../common/core/edits/textEdit.zig").TextReplacement;
const model = @import("../model/inlineCompletionsModel.zig");
const visibility = @import("../model/inlineCompletionIsVisible.zig");
const inline_view = @import("../view/inlineEdits/inlineEditsViewInterface.zig");
const inline_alt = @import("../model/inlineSuggestAlternativeAction.zig");
const SuggestController = @import("../../../suggest/browser/suggestController.zig").SuggestController;
const Subscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const dispatch = @import("../../../../../base/common/windowDispatch.zig");
const time = @import("../../../../../base/common/timeCompat.zig");

pub const InlineCompletionsController = struct {
    pub const ID = "editor.contrib.inlineCompletionsController";
    pub const Transport = struct {
        context: *anyopaque,
        window: *dispatch.Queue,
        keys: ?*@import("inlineCompletionContextKeys.zig").InlineCompletionContextKeys = null,
        enabled: *const fn (*anyopaque) bool,
        request: *const fn (*anyopaque, i64) anyerror!void,
        cancel: *const fn (*anyopaque, bool) void,
        has_request: ?*const fn (*anyopaque) bool = null,
        accepted: *const fn (*anyopaque) anyerror!void,
        accepted_alternative_action: ?*const fn (*anyopaque) void = null,
        refresh: *const fn (*anyopaque) void,
        detach: *const fn (*anyopaque) void,
    };
    editor: *Editor,
    transport: ?Transport = null,
    listeners: [9]?Subscription = @splat(null),
    suggest_listener: ?Subscription = null,
    edit_task: dispatch.Task = .{},
    request_task: dispatch.Task = .{},
    position: Position = .{ .lineNumber = 1, .column = 1 },
    version: u32 = 0,
    accepting: bool = false,
    jumping: bool = false,
    explicit: bool = false,
    request_edits: bool = false,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        self.* = .{ .editor = editor };
        errdefer self.dispose();
        self.listeners[0] = try editor.on_did_change_model_content.listenSignal(self, content);
        self.listeners[1] = try editor.on_did_change_cursor_selection.listenSignal(self, cursor);
        self.listeners[2] = try editor.on_did_type.listenSignal(self, typed);
        self.listeners[3] = try editor.on_did_paste.listenSignal(self, typed);
        self.listeners[4] = try editor.on_did_change_view_focus.listenSignal(self, focus);
        self.listeners[5] = try editor.on_will_change_model.listenSignal(self, stop);
        self.listeners[6] = try editor.on_will_dispose.listenSignal(self, closing);
        self.listeners[7] = try editor.on_did_change_model_language.listenSignal(self, stop);
        self.listeners[8] = try editor.on_did_key_down.listenDisposable(self, onKeyDown);
        return self;
    }

    pub fn bind(self: *@This(), transport: Transport) void {
        self.unbind();
        self.transport = transport;
        self.edit_task = .{ .queue = transport.window, .context = self, .run = onEditDeadline };
        self.request_task = .{ .queue = transport.window, .context = self, .run = onRequestDeadline };
    }

    pub fn unbind(self: *@This()) void {
        const host = self.transport orelse return;
        self.dismiss();
        if (self.suggest_listener) |listener| listener.dispose();
        self.suggest_listener = null;
        self.transport = null;
        host.detach(host.context);
    }

    fn onKeyDown(event: *@import("ui").KeyEvent, self: *@This()) !void {
        if (event.key != .escape or event.mods.ctrl or event.mods.alt or event.from_paste or event.default_prevented) return;
        const host = self.transport orelse return;
        const has_request = host.has_request orelse return;
        if (!has_request(host.context) or !self.eligible()) return;
        const surface = view.ViewBinding.currentView(self.editor) orelse return;
        if (!surface.isFocused() or !surface.hasEditorFocus() or surface.ghost_text.isVisible()) return;
        self.dismiss();
        event.preventDefault();
        event.stopPropagation();
    }

    fn closing(self: *@This()) !void {
        self.unbind();
    }
    fn stop(self: *@This()) !void {
        self.dismiss();
    }
    fn focus(self: *@This()) !void {
        if (!self.editor.hasViewFocus()) self.dismiss();
    }
    fn content(self: *@This()) !void {
        if (self.transport == null or self.accepting) return;
        self.dismiss();
        // Direct insertText and deletion commands have no onDidType event.
        const source = self.editor.cursor_event_source orelse return;
        if (std.mem.eql(u8, source, "api") or std.mem.eql(u8, source, "deleteLeft") or std.mem.eql(u8, source, "deleteRight")) self.schedule(false);
    }

    fn typed(self: *@This()) !void {
        if (self.accepting or self.transport == null) return;
        self.dismiss();
        self.schedule(false);
    }

    fn cursor(self: *@This()) !void {
        if (self.transport == null or self.jumping or self.accepting or self.edit_task.at != null or !self.editor.hasModel()) return;
        if (self.editor.cursorCount() != 1 or !self.editor.modelSelection().isEmpty()) return self.dismiss();
        if (self.editor.modelCursorPosition().equals(self.position)) return;
        self.dismiss();
        self.schedule(true);
    }

    fn schedule(self: *@This(), edits: bool) void {
        if (!self.editor.hasTextFocus()) return;
        const host = self.transport orelse return;
        self.explicit = false;
        self.request_edits = edits;
        self.edit_task.schedule(time.milliTimestamp(host.window.io) + @as(i64, if (edits) 150 else 0));
    }

    fn eligible(self: *@This()) bool {
        const host = self.transport orelse return false;
        if (!self.editor.hasModel() or self.editor.read_only or !host.enabled(host.context) or self.editor.snippet_state.in_snippet_mode) return false;
        if (self.editor.getInstantiatedContribution(SuggestController)) |suggest| if (suggest.isOpen()) return false;
        return true;
    }

    pub fn isCurrent(self: *@This()) bool {
        // A command can explicitly target the writable editor while a
        // picker has focus. Only automatic requests require text focus.
        return (self.explicit or self.editor.hasTextFocus()) and self.eligible() and self.editor.model.getVersionId() == self.version and self.editor.modelCursorPosition().equals(self.position);
    }

    fn capture(self: *@This()) void {
        if (self.suggest_listener == null) {
            if (self.editor.getInstantiatedContribution(SuggestController)) |suggest| self.suggest_listener = suggest.widget.on_did_show.listenSignal(self, stop) catch null;
        }
        self.version = self.editor.model.getVersionId();
        self.position = self.editor.modelCursorPosition();
    }

    fn onEditDeadline(ctx: *anyopaque, now: i64, _: bool) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.eligible() or self.editor.cursorCount() != 1 or !self.editor.modelSelection().isEmpty()) return false;
        self.capture();
        self.request_task.schedule(now + 200);
        return false;
    }
    fn onRequestDeadline(ctx: *anyopaque, now: i64, _: bool) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const host = self.transport orelse return false;
        if (self.isCurrent()) host.request(host.context, now) catch self.dismiss();
        return false;
    }

    pub fn trigger(self: *@This()) !void {
        const host = self.transport orelse return;
        if (!self.eligible()) return;
        self.dismiss();
        self.explicit = true;
        self.request_edits = false;
        self.capture();
        try host.request(host.context, time.milliTimestamp(host.window.io));
    }

    pub fn show(self: *@This(), range: Range, text: []const u8, is_edit: bool, target: ?Position) bool {
        return self.showWithAlternativeAction(range, text, is_edit, target, null);
    }

    pub fn showWithAlternativeAction(self: *@This(), range: Range, text: []const u8, is_edit: bool, target: ?Position, alternative_action: ?inline_alt.InlineSuggestAlternativeAction) bool {
        if (!self.isCurrent()) return false;
        const surface = view.ViewBinding.currentView(self.editor) orelse return false;
        const ghost = surface.ghost_text;
        var has_alternative_action = false;
        if (is_edit) {
            if (!(ghost.showEdit(range, text) catch false)) return false;
            ghost.setJumpPosition(target);
            if (alternative_action) |action| {
                ghost.setAlternativeAction(@ptrCast(&action)) catch {
                    ghost.clear();
                    return false;
                };
                has_alternative_action = true;
            }
        } else {
            const replacement = TextReplacement.init(range, text);
            if (!(visibility.inlineCompletionIsVisible(self.editor.allocator, replacement, null, self.editor.model, self.position) catch false)) return false;
            if (!(ghost.show(range, text) catch false)) return false;
        }
        if (self.transport.?.keys) |keys| {
            keys.suggestion.set(.{ .boolean = !is_edit });
            keys.edit.set(.{ .boolean = is_edit });
            if (is_edit) {
                keys.setEditPosition(inline_view.tabAction(range, self.position) == .accept);
            } else {
                const info: model.IndentationInfo = model.getIndentationInfo(self.editor.model, self.position, ghost.text() orelse "") catch .{};
                keys.has_indent.set(.{ .boolean = info.starts_with_indentation });
                keys.less_than_tab.set(.{ .boolean = info.less_than_tab_size });
                keys.selection.set(.{ .boolean = !self.editor.modelSelection().isEmpty() });
            }
            keys.setAlternativeActionVisible(has_alternative_action);
        }
        surface.layoutContentWidget(surface.ghost_text.widget());
        return true;
    }

    pub fn dismiss(self: *@This()) void {
        const host = self.transport orelse return;
        self.edit_task.schedule(null);
        self.request_task.schedule(null);
        host.cancel(host.context, self.accepting);
        if (host.keys) |keys| keys.clear();
        if (view.ViewBinding.currentView(self.editor)) |surface| {
            if (surface.ghost_text.text() != null) {
                surface.ghost_text.clear();
                surface.layoutContentWidget(surface.ghost_text.widget());
                host.refresh(host.context);
            }
        }
    }

    pub fn jump(self: *@This()) !bool {
        const host = self.transport orelse return false;
        const ghost = (view.ViewBinding.currentView(self.editor) orelse return false).ghost_text;
        if (!ghost.isVisible() or ghost.mode() != .edit) return false;
        const range = ghost.range() orelse return false;
        if (inline_view.tabAction(range, self.editor.modelCursorPosition()) != .jump) return false;
        self.jumping = true;
        defer self.jumping = false;
        if (!try ghost.jump()) return false;
        if (ghost.jumpPosition()) |target| self.position = target;
        if (host.keys) |keys| keys.setEditPosition(inline_view.tabAction(range, self.position) == .accept);
        self.version = self.editor.model.getVersionId();
        host.refresh(host.context);
        return true;
    }

    pub fn accept(self: *@This()) !bool {
        return self.acceptWithAlternative(false);
    }

    pub fn acceptAlternative(self: *@This()) !bool {
        return self.acceptWithAlternative(true);
    }

    fn acceptWithAlternative(self: *@This(), alternative: bool) !bool {
        const host = self.transport orelse return false;
        const ghost = (view.ViewBinding.currentView(self.editor) orelse return false).ghost_text;
        if (!self.eligible() or !ghost.isVisible()) return false;
        if (alternative and ghost.mode() == .edit and ghost.hasAlternativeAction()) {
            self.accepting = true;
            defer self.accepting = false;
            if (host.accepted_alternative_action) |callback| callback(host.context);
            self.dismiss();
            self.schedule(true);
            host.refresh(host.context);
            return true;
        }
        self.accepting = true;
        defer self.accepting = false;
        const was_edit = ghost.mode() == .edit;
        if (!try ghost.accept()) return false;
        errdefer self.dismiss();
        try host.accepted(host.context);
        self.dismiss();
        if (was_edit) self.schedule(true);
        host.refresh(host.context);
        return true;
    }

    pub fn dispose(self: *@This()) void {
        self.unbind();
        for (self.listeners) |listener| if (listener) |sub| sub.dispose();
        self.editor.allocator.destroy(self);
    }
};
