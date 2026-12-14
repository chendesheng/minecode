// Terminal extension-host transport for inline completions. The active editor
// borrows the transport. Its contribution owns scheduling, visibility and edits.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const EditorService = @import("../../services/editor/browser/editorService.zig").EditorService;
const EditorInput = @import("../../common/editor/editorInput.zig").EditorInput;
const configuration = @import("../../../platform/configuration/common/configuration.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const features = @import("mainThreadLanguageFeatures.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const proxy = ext_host_proxy.identifierFromEnum;
const time = @import("../../../base/common/timeCompat.zig");
const uri = @import("../../../base/common/stdUri.zig");
const endpoint = proxy(protocol.ExtHostContext.ExtHostLanguageFeatures);

const Controller = @import("../../../editor/contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController;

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
    controller: ?*Controller = null,
    request_task: dispatch.Task = .{},
    host: *manager.HostManager,
    arena: std.heap.ArenaAllocator,
    pending: ?u32 = null,
    remaining: []const features.InlineProvider = &.{},
    handle: u32 = 0,
    supports_events: bool = false,
    provider_name: ?[]const u8 = null,
    delay_handle: ?u32 = null,
    stale: bool = false,
    list_id: ?i64 = null,
    command: ?std.json.Value = null,
    is_edit: bool = false,
    item_index: ?i64 = null,
    pub fn start(self: *Session, actor: *features.MainThreadLanguageFeatures) !void {
        self.actor = actor;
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
        if (self.controller) |controller| controller.unbind();
    }

    fn from(context: *anyopaque) *Session {
        return @ptrCast(@alignCast(context));
    }
    fn detached(context: *anyopaque) void {
        from(context).controller = null;
    }
    fn enabled(context: *anyopaque) bool {
        const self = from(context);
        return self.has_editor_focus(self.host_context) and self.actor.?.inlineProviders().entries.items.len != 0 and self.configuration.getBool("editor.inlineSuggest.enabled", true);
    }
    fn refresh(context: *anyopaque) void {
        const self = from(context);
        self.request_frame(self.host_context);
    }
    fn startRequest(context: *anyopaque, now: i64) !void {
        try from(context).requestNext(now);
    }
    fn cancel(context: *anyopaque, accepting: bool) void {
        const self = from(context);
        self.request_task.schedule(null);
        if (self.pending) |id| self.host.rpc.cancel(id);
        self.pending = null;
        self.remaining = &.{};
        self.stale = true;
        if (self.is_edit and !accepting and self.supports_events) {
            if (self.list_id) |id| self.host.notify(endpoint, "$handleInlineCompletionRejection", &.{
                .{ .json = .{ .integer = self.handle } }, .{ .json = .{ .integer = id } }, .{ .json = .{ .integer = self.item_index orelse 0 } },
            }) catch {};
        }
        if (self.list_id) |id| self.release(id);
        self.list_id = null;
        self.command = null;
        self.is_edit = false;
        self.item_index = null;
        self.delay_handle = null;
        _ = self.arena.reset(.retain_capacity);
    }

    fn accepted(context: *anyopaque) !void {
        const self = from(context);
        if (self.command) |cmd| {
            if (cmd == .object) {
                if (cmd.object.get("id")) |id| {
                    const args = cmd.object.get("arguments") orelse std.json.Value{ .array = std.json.Array.init(self.arena.allocator()) };
                    if (id == .string and args == .array) try self.host.executeContributedCommand(id.string, args.array.items);
                }
            }
        }
    }

    fn onActiveEditorChange(_: ?*EditorInput, self: *Session) !void {
        try self.updateActiveEditor();
    }

    fn onVisibleEditorsChange(_: void, self: *Session) !void {
        try self.updateActiveEditor();
    }

    fn onProvidersChanged(count: usize, self: *Session) !void {
        _ = count;
        self.dismiss();
    }

    fn updateActiveEditor(self: *Session) !void {
        const next = self.editors.activeEditorPane();

        if (self.controller) |controller| {
            if (next) |tab| if (tab.editor == controller.editor and !tab.editor.read_only and !tab.isImage() and tab.terminal_control == null and tab.markdown_preview == null) return;
        }
        self.detachEditor();
        const tab = next orelse return;
        if (tab.editor.read_only or tab.isImage() or tab.terminal_control != null or tab.markdown_preview != null) return;
        const controller = tab.editor.getContribution(Controller) orelse return;
        controller.bind(.{ .context = self, .window = self.window, .enabled = enabled, .request = startRequest, .cancel = cancel, .accepted = accepted, .refresh = refresh, .detach = detached });
        self.controller = controller;
    }

    pub fn trigger(self: *Session) !void {
        if (self.controller) |ctrl| try ctrl.trigger();
    }
    pub fn dismiss(self: *Session) void {
        if (self.controller) |ctrl| ctrl.dismiss();
    }
    pub fn hide(self: *Session) void {
        self.dismiss();
    }
    pub fn hasSuggestion(self: *Session) bool {
        return self.pending != null or self.list_id != null;
    }
    pub fn jump(self: *Session) !bool {
        return if (self.controller) |ctrl| ctrl.jump() else false;
    }
    pub fn handleTab(self: *Session) !bool {
        return if (self.controller) |ctrl| ctrl.handleTab() else false;
    }
    pub fn accept(self: *Session) !bool {
        return if (self.controller) |ctrl| ctrl.accept() else false;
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
        const ctrl = self.controller orelse return;

        if (!ctrl.isCurrent()) return self.dismiss();
        const editor = ctrl.editor;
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
        try ctx.put(a, "triggerKind", .{ .integer = if (ctrl.explicit or ctrl.request_edits) 1 else 0 });
        try ctx.put(a, "requestUuid", .{ .string = request_uuid });
        try ctx.put(a, "includeInlineCompletions", .{ .bool = !ctrl.request_edits });
        try ctx.put(a, "includeInlineEdits", .{ .bool = ctrl.request_edits });
        try ctx.put(a, "requestIssuedDateTime", .{ .integer = now });
        try ctx.put(a, "earliestShownDateTime", .{ .integer = now });
        self.stale = false;
        self.pending = try self.host.call(endpoint, "$provideInlineCompletions", &.{
            .{ .json = .{ .integer = self.handle } },                                           .{ .json = try uri.jsonComponents(a, editor.model.uri()) },
            .{ .json = try features.positionJson(a, editor.model.interface(), ctrl.position) }, .{ .json = .{ .object = ctx } },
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

        const ctrl = self.controller orelse return;
        const editor = ctrl.editor;
        if (self.stale or !ctrl.isCurrent()) return;
        const items = list.get("items") orelse return;
        if (items != .array) return;
        for (items.array.items) |item| {
            if (item != .object) continue;
            const text = item.object.get("insertText") orelse continue;
            if (text != .string) continue;
            const is_edit = if (item.object.get("isInlineEdit")) |edit| edit == .bool and edit.bool else false;
            if (is_edit != ctrl.request_edits) continue;
            const p = ctrl.position;
            const range = if (item.object.get("range")) |raw| features.rangeFromJson(editor.model.interface(), raw) orelse continue else Range.init(p.lineNumber, p.column, p.lineNumber, p.column);

            const jump_position = if (item.object.get("jumpToPosition")) |raw| positionFromJson(editor.model, raw) else range.startPosition();
            if (!ctrl.show(range, text.string, is_edit, jump_position)) continue;
            self.remaining = &.{};
            self.is_edit = is_edit;
            self.list_id = id.integer;
            self.item_index = if (item.object.get("idx")) |index| if (index == .integer) index.integer else null else null;
            if (is_edit) {
                if (self.status_hint) |hint| {
                    var buffer: [160]u8 = undefined;
                    const message = if (self.provider_name) |name|
                        std.fmt.bufPrint(&buffer, "{s} next edit suggestion on line {d}: Tab to jump/accept, Esc to reject", .{ name, range.startLineNumber }) catch "Next edit suggestion: Tab to jump/accept, Esc to reject"
                    else if (range.startLineNumber != editor.modelCursorPosition().lineNumber)
                        std.fmt.bufPrint(&buffer, "Next edit suggestion on line {d}: Tab to jump/accept, Esc to reject", .{range.startLineNumber}) catch "Next edit suggestion: Tab to jump/accept, Esc to reject"
                    else
                        "Next edit suggestion: Tab to accept, Esc to reject";
                    hint(self.host_context, message);
                }
            }
            if (self.supports_events) {
                if (item.object.get("idx")) |index| self.host.notify(endpoint, "$handleInlineCompletionDidShow", &.{
                    .{ .json = .{ .integer = self.handle } }, .{ .json = id }, .{ .json = index }, .{ .json = text },
                }) catch {};
            }
            if (item.object.get("command")) |cmd| self.command = rpc.cloneJsonValue(self.arena.allocator(), cmd) catch null;
            self.request_frame(self.host_context);
            return;
        }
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
