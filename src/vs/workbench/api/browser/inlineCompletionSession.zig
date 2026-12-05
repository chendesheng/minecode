// Terminal adapter for inlineCompletionsController.ts. Active-editor/model
// events trigger the debounced provider request; stale RPC replies are discarded.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const EditorService = @import("../../services/editor/browser/editorService.zig").EditorService;
const Tab = @import("../../browser/parts/editor/editorPane.zig").Tab;
const EditorInput = @import("../../common/editor/editorInput.zig").EditorInput;
const configuration = @import("../../../platform/configuration/common/configuration.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const view_events = @import("../../../editor/common/viewEvents.zig");
const ViewEventHandler = @import("../../../editor/common/viewEventHandler.zig").ViewEventHandler;
const ModelChange = @import("../../../editor/common/textModelEvents.zig").InternalModelContentChangeEvent;
const SuggestWidget = @import("../../../editor/contrib/suggest/browser/suggestWidget.zig").SuggestWidget;
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const features = @import("mainThreadLanguageFeatures.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const proxy = ext_host_proxy.identifierFromEnum;
const time = @import("../../../base/common/timeCompat.zig");
const visibility = @import("../../../editor/contrib/inlineCompletions/browser/model/inlineCompletionIsVisible.zig");
const inline_view = @import("../../../editor/contrib/inlineCompletions/browser/view/inlineEdits/inlineEditsViewInterface.zig");
const TextReplacement = @import("../../../editor/common/core/edits/textEdit.zig").TextReplacement;
const uri = @import("../../../base/common/stdUri.zig");
const endpoint = proxy(protocol.ExtHostContext.ExtHostLanguageFeatures);

pub const Session = struct {
    editors: EditorService,
    configuration: configuration.IConfigurationService,
    io: std.Io,
    window: *dispatch.Queue,
    host_context: *anyopaque,
    has_editor_focus: *const fn (*anyopaque) bool,
    request_frame: *const fn (*anyopaque) void,
    status_hint: ?*const fn (*anyopaque, []const u8) void = null,
    actor: ?*features.MainThreadLanguageFeatures = null,
    active_listener: ?usize = null,
    visible_listener: ?usize = null,
    provider_listener: ?usize = null,
    content_listener: ?usize = null,
    suggest_listener: ?usize = null,
    suggest_widget: ?*SuggestWidget = null,
    view_handler: ViewEventHandler = .{},
    edit_task: dispatch.Task = .{},
    request_task: dispatch.Task = .{},
    tab: ?*Tab = null,
    accepting: bool = false,
    host: *manager.HostManager,
    arena: std.heap.ArenaAllocator,
    version: u32 = 0,
    position: Position = .{ .lineNumber = 1, .column = 1 },
    pending: ?u32 = null,
    remaining: []const features.InlineProvider = &.{},
    handle: u32 = 0,
    supports_events: bool = false,
    provider_name: ?[]const u8 = null,
    delay_handle: ?u32 = null,
    stale: bool = false,
    list_id: ?i64 = null,
    command: ?std.json.Value = null,
    request_edits: bool = false,
    is_edit: bool = false,
    item_index: ?i64 = null,
    jump_position: ?Position = null,
    jumping: bool = false,

    pub fn start(self: *Session, actor: *features.MainThreadLanguageFeatures) !void {
        self.actor = actor;
        self.edit_task = .{ .queue = self.window, .context = self, .run = onEditDeadline };
        self.request_task = .{ .queue = self.window, .context = self, .run = onRequestDeadline };
        self.active_listener = try self.editors.onDidActiveEditorChange().listen(self, onActiveEditorChange);
        self.visible_listener = try self.editors.onDidVisibleEditorsChange().listen(self, onVisibleEditorsChange);
        self.provider_listener = try actor.inlineProviders().on_did_change.listen(self, onProvidersChanged);
        try self.updateActiveEditor();
    }

    pub fn deinit(self: *Session) void {
        if (self.active_listener) |listener| self.editors.onDidActiveEditorChange().unlisten(listener);
        if (self.visible_listener) |listener| self.editors.onDidVisibleEditorsChange().unlisten(listener);
        if (self.provider_listener) |listener| self.actor.?.inlineProviders().on_did_change.unlisten(listener);
        self.detachEditor();
        self.arena.deinit();
    }

    fn detachEditor(self: *Session) void {
        self.dismiss();
        if (self.suggest_widget) |widget| {
            if (self.suggest_listener) |listener| widget.on_did_show.unlisten(listener);
        }
        self.suggest_widget = null;
        self.suggest_listener = null;
        if (self.tab) |tab| {
            if (self.content_listener) |listener| tab.editor.model.removeDidChangeContentListener(listener);
            tab.editor.removeViewEventHandler(&self.view_handler);
        }
        self.tab = null;
        self.content_listener = null;
    }

    fn onActiveEditorChange(_: ?*EditorInput, self: *Session) !void {
        try self.updateActiveEditor();
    }

    fn onVisibleEditorsChange(_: void, self: *Session) !void {
        try self.updateActiveEditor();
    }

    fn onProvidersChanged(count: usize, self: *Session) !void {
        if (count == 0) self.dismiss();
    }

    fn updateActiveEditor(self: *Session) !void {
        const next = self.editors.activeEditorPane();
        if (self.tab == next) return;
        self.detachEditor();
        const tab = next orelse return;
        if (tab.editor.read_only or tab.isImage() or tab.terminal_control != null or tab.markdown_preview != null) return;
        self.tab = tab;
        self.view_handler = ViewEventHandler.init(self, .{ .onCursorStateChanged = onCursorChange, .onFocusChanged = onFocusChange });
        self.content_listener = try tab.editor.model.onDidChangeContentWithContextId(self, onContentChange);
        tab.editor.addViewEventHandler(&self.view_handler);
    }

    fn onContentChange(_: ModelChange, self: *Session) !void {
        if (self.accepting) return;
        self.request_edits = false;
        self.dismiss();
        // The command runner updates the cursor after the model emits content
        // changes. Observe the final selection in the next window turn.
        self.edit_task.schedule(time.milliTimestamp(self.window.io));
    }

    fn onCursorChange(context: *anyopaque, event: *const view_events.ViewCursorStateChangedEvent) bool {
        const self: *Session = @ptrCast(@alignCast(context));
        if (self.accepting or self.jumping or self.edit_task.at != null) return false;
        const selection = if (event.modelSelections.len == 1) event.modelSelections[0] else null;
        if (selection == null or !selection.?.isEmpty() or selection.?.getPosition().equals(self.position)) return false;
        // A cursor move that did not come from typing starts a next-edit
        // request. Content changes schedule the completion request instead.
        self.dismiss();
        self.request_edits = true;
        self.edit_task.schedule(time.milliTimestamp(self.window.io) + 150);
        return false;
    }

    fn onFocusChange(context: *anyopaque, event: *const view_events.ViewFocusChangedEvent) bool {
        const self: *Session = @ptrCast(@alignCast(context));
        if (!event.isFocused) self.dismiss();
        return false;
    }

    fn onSuggestShown(_: *SuggestWidget, self: *Session) !void {
        self.dismiss();
    }

    fn onEditDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *Session = @ptrCast(@alignCast(context));
        const tab = self.tab orelse return false;
        if (!self.eligible(tab)) return false;
        if (tab.editor.cursorCount() != 1 or !tab.editor.modelSelection().isEmpty()) return false;
        if (tab.controllers) |controllers| {
            if (self.suggest_listener == null) {
                if (controllers.editor.getContribution(@import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController)) |suggest| {
                    self.suggest_widget = suggest.widget;
                    self.suggest_listener = suggest.widget.on_did_show.listen(self, onSuggestShown) catch null;
                }
            }
        }
        self.version = tab.editor.model.getVersionId();
        self.position = tab.editor.modelCursorPosition();
        self.request_task.schedule(now + 200);
        return false;
    }

    fn eligible(self: *Session, tab: *Tab) bool {
        if (!self.has_editor_focus(self.host_context) or tab.editor.read_only or tab.markdown_preview != null) return false;
        if (self.actor == null or self.actor.?.inlineProviders().entries.items.len == 0) return false;
        if (!self.configuration.getBool("editor.inlineSuggest.enabled", true)) return false;
        if (tab.editor.snippet_state.in_snippet_mode) return false;
        if (tab.editor.getInstantiatedContribution(@import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController)) |suggest| if (suggest.isOpen()) return false;
        return true;
    }

    /// True while the session still owns a shown edit or an in-flight list,
    /// even when its view was invalidated by a model version change.
    pub fn hasSuggestion(self: *Session) bool {
        return self.is_edit or self.list_id != null or self.pending != null;
    }

    /// The command-palette trigger runs the provider immediately instead of
    /// waiting for the next typing/cursor deadline.
    pub fn trigger(self: *Session) !void {
        const tab = self.tab orelse return;
        if (!self.eligible(tab)) return;
        self.request_edits = false;
        self.dismiss();
        self.version = tab.editor.model.getVersionId();
        self.position = tab.editor.modelCursorPosition();
        try self.requestNext(time.milliTimestamp(self.window.io));
    }

    pub fn hide(self: *Session) void {
        self.dismiss();
    }

    /// Moves the cursor to a visible inline edit without accepting it.
    pub fn jump(self: *Session) !bool {
        const tab = self.tab orelse return false;
        if (!tab.view.ghost_text.isVisible() or tab.view.ghost_text.mode() != .edit) return false;
        const range = tab.view.ghost_text.range() orelse return false;
        if (inline_view.tabAction(range, tab.editor.modelCursorPosition()) != .jump) return false;
        self.jumping = true;
        defer self.jumping = false;
        if (!try tab.view.ghost_text.jump()) return false;
        if (tab.view.ghost_text.jumpPosition()) |target| self.position = target;
        self.version = tab.editor.model.getVersionId();
        self.request_frame(self.host_context);
        return true;
    }

    pub fn dismiss(self: *Session) void {
        self.edit_task.schedule(null);
        self.request_task.schedule(null);
        if (self.pending) |id| self.host.rpc.cancel(id);
        self.pending = null;
        self.remaining = &.{};
        self.stale = true;
        if (self.tab) |tab| {
            if (tab.view.ghost_text.text() != null) {
                tab.view.ghost_text.clear();
                tab.view.invalidate();
                self.request_frame(self.host_context);
            }
        }
        if (self.is_edit and !self.accepting and self.supports_events) {
            if (self.list_id) |id| self.host.notify(endpoint, "$handleInlineCompletionRejection", &.{
                .{ .json = .{ .integer = self.handle } }, .{ .json = .{ .integer = id } }, .{ .json = .{ .integer = self.item_index orelse 0 } },
            }) catch {};
        }
        if (self.list_id) |id| self.release(id);
        self.list_id = null;
        self.command = null;
        self.is_edit = false;
        self.item_index = null;
        self.jump_position = null;
        self.delay_handle = null;
        _ = self.arena.reset(.retain_capacity);
    }

    fn release(self: *Session, id: i64) void {
        var reason: std.json.ObjectMap = .empty;
        reason.put(self.arena.allocator(), "kind", .{ .string = "other" }) catch return;
        self.host.notify(endpoint, "$freeInlineCompletionsList", &.{ .{ .json = .{ .integer = self.handle } }, .{ .json = .{ .integer = id } }, .{ .json = .{ .object = reason } } }) catch {};
    }

    fn onRequestDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *Session = @ptrCast(@alignCast(context));
        self.requestNext(now) catch self.dismiss();
        return false;
    }

    fn requestNext(self: *Session, now: i64) !void {
        const tab = self.tab orelse return;
        if (!self.eligible(tab) or tab.editor.model.getVersionId() != self.version or !tab.editor.modelCursorPosition().equals(self.position)) {
            self.dismiss();
            return;
        }
        const editor = tab.editor;
        const a = self.arena.allocator();
        if (self.pending) |request| {
            self.host.rpc.cancel(request);
            self.pending = null;
        } else if (self.stale) {
            self.remaining = try self.actor.?.inlineProviders().ordered(a, editor.model, false);
        }
        self.stale = false;
        if (self.remaining.len == 0) return;
        const provider = self.remaining[0];
        if (provider.debounce_delay_ms) |delay| {
            if (delay > 0 and self.delay_handle != provider.handle) {
                self.delay_handle = provider.handle;
                self.request_task.schedule(now + @as(i64, @intCast(delay)));
                return;
            }
        }
        self.delay_handle = null;
        self.remaining = self.remaining[1..];
        self.handle = provider.handle;
        self.supports_events = provider.supports_events;
        self.provider_name = provider.display_name;
        var uuid: [16]u8 = undefined;
        self.io.random(&uuid);
        uuid[6] = (uuid[6] & 0x0f) | 0x40;
        uuid[8] = (uuid[8] & 0x3f) | 0x80;
        const hex = std.fmt.bytesToHex(uuid, .lower);
        const request_uuid = try std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..] });
        var ctx: std.json.ObjectMap = .empty;
        try ctx.put(a, "triggerKind", .{ .integer = if (self.request_edits) 1 else 0 });
        try ctx.put(a, "requestUuid", .{ .string = request_uuid });
        try ctx.put(a, "includeInlineCompletions", .{ .bool = !self.request_edits });
        try ctx.put(a, "includeInlineEdits", .{ .bool = self.request_edits });
        try ctx.put(a, "requestIssuedDateTime", .{ .integer = now });
        try ctx.put(a, "earliestShownDateTime", .{ .integer = now });
        self.stale = false;
        self.pending = try self.host.call(endpoint, "$provideInlineCompletions", &.{
            .{ .json = .{ .integer = self.handle } },                                           .{ .json = try uri.jsonComponents(a, editor.model.uri()) },
            .{ .json = try features.positionJson(a, editor.model.interface(), self.position) }, .{ .json = .{ .object = ctx } },
        }, .None, .{ .context = self, .callback = receive });
        self.request_task.schedule(now + 15_000);
    }

    fn receive(context: *anyopaque, reply: rpc.Reply) void {
        const self: *Session = @ptrCast(@alignCast(context));
        self.pending = null;
        self.request_task.schedule(null);
        defer if (self.remaining.len > 0 and !self.stale) self.request_task.schedule(time.milliTimestamp(self.window.io));
        if (reply != .json or reply.json != .object) return;
        const list = reply.json.object;
        const id = list.get("pid") orelse return;
        if (id != .integer) return;
        defer if (self.list_id == null) self.release(id.integer);
        const tab = self.tab orelse return;
        const editor = tab.editor;
        if (self.stale or !self.eligible(tab) or editor.model.getVersionId() != self.version or !editor.modelCursorPosition().equals(self.position)) return;
        const items = list.get("items") orelse return;
        if (items != .array) return;
        for (items.array.items) |item| {
            if (item != .object) continue;
            const text = item.object.get("insertText") orelse continue;
            if (text != .string) continue;
            const is_edit = if (item.object.get("isInlineEdit")) |edit| edit == .bool and edit.bool else false;
            if (is_edit != self.request_edits) continue;
            const p = self.position;
            const range = if (item.object.get("range")) |raw| features.rangeFromJson(editor.model.interface(), raw) orelse continue else Range.init(p.lineNumber, p.column, p.lineNumber, p.column);
            if (!is_edit) {
                const replacement = TextReplacement.init(range, text.string);
                if (!(visibility.inlineCompletionIsVisible(self.arena.allocator(), replacement, null, editor.model, self.position) catch false)) continue;
            }
            const shown = if (is_edit)
                tab.view.ghost_text.showEdit(range, text.string) catch false
            else
                tab.view.ghost_text.show(range, text.string) catch false;
            if (!shown) continue;
            self.remaining = &.{};
            self.is_edit = is_edit;
            self.list_id = id.integer;
            self.item_index = if (item.object.get("idx")) |index| if (index == .integer) index.integer else null else null;
            if (is_edit) {
                self.jump_position = if (item.object.get("jumpToPosition")) |raw| positionFromJson(editor.model, raw) else range.startPosition();
                tab.view.ghost_text.setJumpPosition(self.jump_position);
                if (self.status_hint) |hint| {
                    var buffer: [160]u8 = undefined;
                    const message = if (self.provider_name) |name|
                        std.fmt.bufPrint(&buffer, "{s} next edit suggestion on line {d}: Tab to jump/accept, Esc to reject", .{ name, range.startLineNumber }) catch "Next edit suggestion: Tab to jump/accept, Esc to reject"
                    else if (range.startLineNumber != tab.editor.modelCursorPosition().lineNumber)
                        std.fmt.bufPrint(&buffer, "Next edit suggestion on line {d}: Tab to jump/accept, Esc to reject", .{range.startLineNumber}) catch "Next edit suggestion: Tab to jump/accept, Esc to reject"
                    else
                        "Next edit suggestion: Tab to accept, Esc to reject";
                    hint(self.host_context, message);
                }
            } else {
                self.jump_position = null;
            }
            if (self.supports_events) {
                if (item.object.get("idx")) |index| self.host.notify(endpoint, "$handleInlineCompletionDidShow", &.{
                    .{ .json = .{ .integer = self.handle } }, .{ .json = id }, .{ .json = index }, .{ .json = text },
                }) catch {};
            }
            if (item.object.get("command")) |cmd| self.command = rpc.cloneJsonValue(self.arena.allocator(), cmd) catch null;
            tab.view.invalidate();
            self.request_frame(self.host_context);
            return;
        }
    }

    /// Tab accepts a completion, or jumps to an inline edit that is not under
    /// the cursor. A second Tab accepts the edit.
    pub fn handleTab(self: *Session) !bool {
        const tab = self.tab orelse return false;
        if (!tab.view.ghost_text.isVisible()) return false;
        if (tab.view.ghost_text.mode() == .edit) {
            const cursor = tab.editor.modelCursorPosition();
            const range = tab.view.ghost_text.range() orelse return false;
            if (inline_view.tabAction(range, cursor) == .jump) {
                self.jumping = true;
                defer self.jumping = false;
                if (!try tab.view.ghost_text.jump()) return false;
                if (tab.view.ghost_text.jumpPosition()) |target| self.position = target;
                self.version = tab.editor.model.getVersionId();
                self.request_frame(self.host_context);
                return true;
            }
        }
        return self.accept();
    }

    pub fn accept(self: *Session) !bool {
        const tab = self.tab orelse return false;
        self.accepting = true;
        defer self.accepting = false;
        const was_edit = tab.view.ghost_text.mode() == .edit;
        if (!self.eligible(tab) or !try tab.view.ghost_text.accept()) return false;
        if (self.command) |cmd| {
            if (cmd == .object) {
                if (cmd.object.get("id")) |id| {
                    const args = cmd.object.get("arguments") orelse std.json.Value{ .array = std.json.Array.init(self.arena.allocator()) };
                    if (id == .string and args == .array) try self.host.executeContributedCommand(id.string, args.array.items);
                }
            }
        }
        self.dismiss();
        if (was_edit) {
            // Upstream asks for the next edit after an accepted edit.
            self.request_edits = true;
            self.edit_task.schedule(time.milliTimestamp(self.window.io) + 150);
        }
        self.request_frame(self.host_context);
        return true;
    }

    fn positionFromJson(model: *@import("../../../editor/common/model/textModel.zig").TextModel, value: std.json.Value) ?Position {
        if (value != .object) return null;
        const line = value.object.get("lineNumber") orelse return null;
        const column = value.object.get("column") orelse return null;
        if (line != .integer or column != .integer or line.integer < 1) return null;
        const line_number: usize = @intCast(line.integer);
        const offset: usize = @intCast(column.integer);
        if (line_number > model.getLineCount()) return null;
        var content = model.getLineContent(line_number) catch return null;
        defer content.deinit();
        return Position.init(line_number, @import("../common/positionConverter.zig").columnForUtf16Offset(content.items, offset));
    }
};
