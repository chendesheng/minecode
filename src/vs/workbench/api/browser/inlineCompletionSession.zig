// Terminal extension-host transport for inline completions. The active editor
// borrows the transport. Its contribution owns scheduling, visibility and edits.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ext_host_proxy = @import("../common/extHostProxy.zig");
const EditorService = @import("../../services/editor/browser/editorService.zig").EditorService;
const EditorInput = @import("../../common/editor/editorInput.zig").EditorInput;
const configuration = @import("../../../platform/configuration/common/configuration.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const TextModel = @import("../../../editor/common/model/textModel.zig").TextModel;
const features = @import("mainThreadLanguageFeatures.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const proxy = ext_host_proxy.identifierFromEnum;
const time = @import("../../../base/common/timeCompat.zig");
const uri = @import("../../../base/common/stdUri.zig");
const endpoint = proxy(protocol.ExtHostContext.ExtHostLanguageFeatures);
const snippetParser = @import("../../../editor/contrib/snippet/browser/snippetParser.zig");
const SnippetController2 = @import("../../../editor/contrib/snippet/browser/snippetController2.zig").SnippetController2;

const Controller = @import("../../../editor/contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController;
const inline_alt = @import("../../../editor/contrib/inlineCompletions/browser/model/inlineSuggestAlternativeAction.zig");

const CancelReason = enum { accepted, rejected, ignored };

pub const Session = struct {
    editors: EditorService,
    keys: @import("../../../editor/contrib/inlineCompletions/browser/controller/inlineCompletionContextKeys.zig").InlineCompletionContextKeys,
    configuration: configuration.IConfigurationService,
    io: std.Io,
    window: *dispatch.Queue,
    host_context: *anyopaque,
    request_frame: *const fn (*anyopaque) void,
    statusbar: ?@import("../../services/statusbar/browser/statusbar.zig").IStatusbarService = null,
    actor: ?*features.MainThreadLanguageFeatures = null,
    active_listener: ?usize = null,
    visible_listener: ?usize = null,
    provider_listener: ?usize = null,
    change_listener: ?usize = null,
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
    change_hint_json: ?[]u8 = null,
    force_automatic: bool = false,
    pending_cancel_reason: ?CancelReason = null,
    accepted_suggestion: bool = false,
    shown_version: u32 = 0,
    shown_language: ?[]const u8 = null,
    snippet_template: ?[]const u8 = null,
    snippet_preview: ?[]const u8 = null,
    snippet_range: ?Range = null,
    alternative_action_json: ?std.json.Value = null,
    accepted_alternative_action: bool = false,
    execute_command: ?*const fn (context: *anyopaque, id: []const u8, args: []const std.json.Value, arena: Allocator) anyerror!?std.json.Value = null,
    pub fn start(self: *Session, actor: *features.MainThreadLanguageFeatures) !void {
        self.actor = actor;
        self.request_task = .{ .queue = self.window, .context = self, .run = onRequestDeadline };
        self.active_listener = try self.editors.onDidActiveEditorChange().listen(self, onActiveEditorChange);
        self.visible_listener = try self.editors.onDidVisibleEditorsChange().listen(self, onVisibleEditorsChange);
        self.provider_listener = try actor.inlineProviders().on_did_change.listen(self, onProvidersChanged);
        self.change_listener = try actor.inlineCompletionChanges().listen(self, onInlineCompletionChange);
        try self.updateActiveEditor();
    }

    pub fn deinit(self: *Session) void {
        if (self.change_listener) |listener| self.actor.?.inlineCompletionChanges().unlisten(listener);
        self.change_listener = null;
        if (self.active_listener) |listener| self.editors.onDidActiveEditorChange().unlisten(listener);
        if (self.visible_listener) |listener| self.editors.onDidVisibleEditorsChange().unlisten(listener);
        if (self.provider_listener) |listener| self.actor.?.inlineProviders().on_did_change.unlisten(listener);
        if (self.change_hint_json) |json| self.allocator().free(json);
        self.change_hint_json = null;
        self.detachEditor();
        self.keys.deinit();
        self.arena.deinit();
    }

    fn allocator(self: *const Session) Allocator {
        return self.arena.child_allocator;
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
        return self.actor.?.inlineProviders().entries.items.len != 0 and self.configuration.getBool("editor.inlineSuggest.enabled", true);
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
        const reason = self.cancelReason(accepting);
        self.pending_cancel_reason = null;
        self.request_task.schedule(null);
        if (self.pending) |id| self.host.rpc.cancel(id);
        self.pending = null;
        self.remaining = &.{};
        self.stale = true;
        if (self.list_id) |id| {
            if (self.supports_events) {
                self.notifyEndOfLife(id, reason);
                if (reason == .rejected) self.notifyRejection(id);
            }
            self.release(id);
        }
        self.list_id = null;
        self.command = null;
        self.is_edit = false;
        self.item_index = null;
        self.delay_handle = null;
        self.accepted_suggestion = false;
        self.shown_version = 0;
        self.shown_language = null;
        self.snippet_template = null;
        self.snippet_preview = null;
        self.snippet_range = null;
        self.alternative_action_json = null;
        self.accepted_alternative_action = false;
        _ = self.arena.reset(.retain_capacity);
    }

    fn cancelReason(self: *const Session, accepting: bool) CancelReason {
        if (accepting or self.accepted_suggestion) return .accepted;
        if (self.pending_cancel_reason) |reason| return reason;
        // Escape calls controller.dismiss directly rather than passing a
        // reason. A still-current, still-shown suggestion was therefore
        // explicitly rejected; edited text, moved cursors, focus changes and
        // provider refreshes are automatic cancellations and are ignored.
        if (self.controller) |ctrl| {
            if (ctrl.isCurrent() and ctrl.editor.model.getVersionId() == self.shown_version) {
                if (self.shown_language == null or std.mem.eql(u8, self.shown_language.?, ctrl.editor.model.getLanguageId())) return .rejected;
            }
        }
        return .ignored;
    }

    fn notifyEndOfLife(self: *Session, id: i64, reason: CancelReason) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const reason_json = endOfLifeReasonJson(a, reason, self.accepted_alternative_action) catch return;
        self.host.notify(endpoint, "$handleInlineCompletionEndOfLifetime", &.{
            .{ .json = .{ .integer = self.handle } },
            .{ .json = .{ .integer = id } },
            .{ .json = .{ .integer = self.item_index orelse 0 } },
            .{ .json = .{ .object = reason_json } },
        }) catch {};
    }

    fn notifyRejection(self: *Session, id: i64) void {
        self.host.notify(endpoint, "$handleInlineCompletionRejection", &.{
            .{ .json = .{ .integer = self.handle } },
            .{ .json = .{ .integer = id } },
            .{ .json = .{ .integer = self.item_index orelse 0 } },
        }) catch {};
    }

    fn accepted(context: *anyopaque) !void {
        const self = from(context);
        self.accepted_suggestion = true;
        self.accepted_alternative_action = false;
        if (self.snippet_template) |template| {
            if (self.snippet_preview) |preview| {
                if (self.snippet_range) |range| try self.acceptSnippet(template, preview, range);
            }
        }
        try self.executeCompletionCommand();
    }

    fn executeCompletionCommand(self: *Session) !void {
        if (self.command) |cmd| {
            if (cmd == .object) {
                if (cmd.object.get("id")) |id| {
                    const args = cmd.object.get("arguments") orelse std.json.Value{ .array = std.json.Array.init(self.arena.allocator()) };
                    if (id == .string and args == .array) try self.host.executeContributedCommand(id.string, args.array.items);
                }
            }
        }
    }

    fn acceptedAlternativeAction(context: *anyopaque) void {
        const self = from(context);
        self.accepted_suggestion = true;
        self.accepted_alternative_action = true;
        self.executeAlternativeActionCommand();
        self.executeCompletionCommand() catch |err| {
            std.log.scoped(.inline_completions).warn("inline completion command failed: {s}", .{@errorName(err)});
        };
    }

    fn executeAlternativeActionCommand(self: *Session) void {
        const raw = self.alternative_action_json orelse return;
        if (raw != .object) return;
        const command = raw.object.get("command") orelse return;
        if (command != .object) return;
        const id_value = command.object.get("id") orelse return;
        if (id_value != .string) return;
        const args_value = command.object.get("arguments") orelse .null;
        const args: []const std.json.Value = if (args_value == .array) args_value.array.items else &.{};
        if (self.execute_command) |execute| {
            _ = execute(self.host_context, id_value.string, args, self.arena.allocator()) catch |err| {
                std.log.scoped(.inline_completions).warn("inline completion alternative action failed: {s}", .{@errorName(err)});
            };
        } else {
            self.host.executeContributedCommand(id_value.string, args) catch |err| {
                std.log.scoped(.inline_completions).warn("inline completion alternative action failed: {s}", .{@errorName(err)});
            };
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

    fn onInlineCompletionChange(change: features.InlineCompletionChange, self: *Session) !void {
        if (!self.actor.?.supportsInlineCompletionOnDidChange(change.handle)) return;
        const ctrl = self.controller orelse return;
        if (!enabled(self) or !ctrl.isCurrent()) return;
        // An active suggestion from another provider takes precedence, as in
        // upstream InlineCompletionsModel's onDidChange subscription.
        if (self.list_id != null and self.handle != change.handle) return;
        if (self.change_hint_json) |old| self.allocator().free(old);
        self.change_hint_json = null;
        if (change.hint) |hint| self.change_hint_json = try std.json.Stringify.valueAlloc(self.allocator(), hint, .{});
        self.force_automatic = true;
        self.dismiss();
        self.request_task.schedule(time.milliTimestamp(self.window.io));
    }

    fn updateActiveEditor(self: *Session) !void {
        const next = self.editors.activeEditorPane();

        if (self.controller) |controller| {
            if (next) |tab| if (tab.editor == controller.editor and !tab.editor.read_only and !tab.isImage() and tab.terminal_control == null and tab.markdown_preview == null) return;
        }
        self.pending_cancel_reason = .ignored;
        self.detachEditor();
        self.pending_cancel_reason = null;
        const tab = next orelse return;
        if (tab.editor.read_only or tab.isImage() or tab.terminal_control != null or tab.markdown_preview != null) return;
        const controller = tab.editor.getContribution(Controller) orelse return;
        controller.bind(.{ .context = self, .keys = &self.keys, .window = self.window, .enabled = enabled, .request = startRequest, .cancel = cancel, .has_request = hasRequest, .accepted = accepted, .accepted_alternative_action = acceptedAlternativeAction, .refresh = refresh, .detach = detached });
        self.controller = controller;
    }

    pub fn dismiss(self: *Session) void {
        self.pending_cancel_reason = .ignored;
        if (self.controller) |ctrl| ctrl.dismiss();
        self.pending_cancel_reason = null;
    }
    fn hasRequest(context: *anyopaque) bool {
        const self = from(context);
        return self.pending != null or self.list_id != null;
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
        if (self.remaining.len == 0) {
            self.force_automatic = false;
            return;
        }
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
        var change_hint: ?std.json.Value = null;
        if (self.change_hint_json) |json| {
            change_hint = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch null;
            self.clearChangeHint();
        }
        var ctx: std.json.ObjectMap = .empty;
        try ctx.put(a, "triggerKind", .{ .integer = inlineCompletionTriggerKind(ctrl.explicit and !self.force_automatic) });
        self.force_automatic = false;
        if (change_hint) |hint| try ctx.put(a, "changeHint", hint);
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
        const a = self.arena.allocator();
        for (items.array.items) |item| {
            if (item != .object) continue;
            const insert_value = item.object.get("insertText") orelse continue;
            const text = (inlineCompletionInsertText(a, insert_value) catch continue) orelse continue;
            var snippet_template: ?[]const u8 = null;
            if (insert_value == .object) {
                if (insert_value.object.get("snippet")) |snippet_value| {
                    if (snippet_value == .string) snippet_template = a.dupe(u8, snippet_value.string) catch continue;
                }
            }
            const is_edit = if (item.object.get("isInlineEdit")) |edit| edit == .bool and edit.bool else false;
            if (is_edit != ctrl.request_edits) continue;
            const p = ctrl.position;
            const range = if (item.object.get("range")) |raw| features.rangeFromJson(editor.model.interface(), raw) orelse continue else getDefaultRange(editor.model, p);

            const jump_position = if (item.object.get("jumpToPosition")) |raw| positionFromJson(editor.model, raw) else range.startPosition();
            var alternative_action: ?inline_alt.InlineSuggestAlternativeAction = null;
            var alternative_action_json: ?std.json.Value = null;
            if (is_edit) {
                if (item.object.get("alternativeAction")) |raw| {
                    alternative_action = inline_alt.InlineSuggestAlternativeAction.fromJson(a, raw) catch null;
                    if (alternative_action != null) alternative_action_json = rpc.cloneJsonValue(a, raw) catch null;
                }
            }
            if (!ctrl.showWithAlternativeAction(range, text, is_edit, jump_position, alternative_action)) continue;
            self.remaining = &.{};
            self.is_edit = is_edit;
            self.list_id = id.integer;
            self.item_index = if (item.object.get("idx")) |index| if (index == .integer) index.integer else null else null;
            self.shown_version = editor.model.getVersionId();
            self.shown_language = a.dupe(u8, editor.model.getLanguageId()) catch null;
            self.snippet_template = snippet_template;
            self.snippet_preview = if (snippet_template != null) text else null;
            self.snippet_range = if (snippet_template != null) range else null;
            self.alternative_action_json = alternative_action_json;
            if (is_edit) {
                if (self.statusbar) |statusbar| {
                    var buffer: [160]u8 = undefined;
                    const message = if (self.provider_name) |name|
                        std.fmt.bufPrint(&buffer, "{s} next edit suggestion on line {d}: Tab to jump/accept, Esc to reject", .{ name, range.startLineNumber }) catch "Next edit suggestion: Tab to jump/accept, Esc to reject"
                    else if (range.startLineNumber != editor.modelCursorPosition().lineNumber)
                        std.fmt.bufPrint(&buffer, "Next edit suggestion on line {d}: Tab to jump/accept, Esc to reject", .{range.startLineNumber}) catch "Next edit suggestion: Tab to jump/accept, Esc to reject"
                    else
                        "Next edit suggestion: Tab to accept, Esc to reject";
                    statusbar.showHint(message);
                }
            }
            if (self.supports_events) {
                if (item.object.get("idx")) |index| self.host.notify(endpoint, "$handleInlineCompletionDidShow", &.{
                    .{ .json = .{ .integer = self.handle } }, .{ .json = id }, .{ .json = index }, .{ .json = .{ .string = text } },
                }) catch {};
            }
            if (item.object.get("command")) |cmd| self.command = rpc.cloneJsonValue(self.arena.allocator(), cmd) catch null;
            self.request_frame(self.host_context);
            return;
        }
    }

    fn clearChangeHint(self: *Session) void {
        if (self.change_hint_json) |json| self.allocator().free(json);
        self.change_hint_json = null;
    }

    fn acceptSnippet(self: *Session, template: []const u8, preview: []const u8, range: Range) !void {
        const editor = if (self.controller) |ctrl| ctrl.editor else return;
        const snippet_controller = editor.getContribution(SnippetController2) orelse return;
        const start_offset = editor.model.getOffsetAt(range.startPosition());
        // In CRLF models, ghost text normalizes bare `\n` to `\r\n`, so the
        // inserted byte length exceeds `preview.len` by one `\r` per bare `\n`.
        var inserted_len: usize = preview.len;
        if (editor.model.getEOL() == .CRLF) {
            for (preview, 0..) |ch, i| {
                if (ch == '\n' and (i == 0 or preview[i - 1] != '\r')) inserted_len += 1;
            }
        }
        const end_position = editor.model.getPositionAt(start_offset + inserted_len);
        const inserted_range = Range.init(range.startLineNumber, range.startColumn, end_position.lineNumber, end_position.column);
        // ghostText accepted the plain preview over `range`; replace that
        // preview with a real snippet session at the original start.
        try editor.replaceRange(inserted_range, "");
        try editor.setCursorPosition(range.startPosition());
        try snippet_controller.insert(template, .{ .undo_stop_before = false });
    }

    fn positionFromJson(model: *@import("../../../editor/common/model/textModel.zig").TextModel, value: std.json.Value) ?Position {
        if (value != .object) return null;
        const line = value.object.get("lineNumber") orelse return null;
        const column = value.object.get("column") orelse return null;
        if (line != .integer or column != .integer or line.integer < 1 or column.integer < 1) return null;
        const line_number: usize = @intCast(line.integer);
        const offset: usize = @intCast(column.integer);
        if (line_number > model.getLineCount()) return null;
        var content = model.getLineContent(line_number) catch return null;
        defer content.deinit();
        return Position.init(line_number, @import("../common/positionConverter.zig").columnForUtf16Offset(content.items, offset));
    }
};

/// Upstream `provideInlineCompletions.ts#getDefaultRange`: replace the whole
/// current word through the end of the line, or from the cursor to the end
/// when there is no word at the position. Columns stay in UTF-8 editor units.
pub fn getDefaultRange(model: *TextModel, position: Position) Range {
    const max_column = model.getLineMaxColumn(position.lineNumber);
    if (model.getWordAtPosition(position)) |word_value| {
        var word = word_value;
        defer word.deinit();
        return Range.init(position.lineNumber, word.startColumn, position.lineNumber, max_column);
    }
    return Range.init(position.lineNumber, position.column, position.lineNumber, max_column);
}

/// Decodes an inline completion's `insertText`. Plain strings are copied;
/// `{ snippet }` values use the ported snippet parser to produce the same
/// plain-text preview as upstream's `snippet.toString()`.
pub fn inlineCompletionInsertText(allocator: Allocator, value: std.json.Value) !?[]u8 {
    return switch (value) {
        .string => |text| try allocator.dupe(u8, text),
        .object => |object| blk: {
            const snippet_value = object.get("snippet") orelse break :blk null;
            if (snippet_value != .string) break :blk null;
            break :blk snippetParser.asInsertText(allocator, snippet_value.string) catch try allocator.dupe(u8, snippet_value.string);
        },
        else => null,
    };
}

/// `InlineCompletionTriggerKind.Explicit` is only for an actual explicit
/// invocation. Automatic next-edit requests (`request_edits`) remain
/// Automatic, matching upstream.
pub fn inlineCompletionTriggerKind(explicit: bool) i64 {
    return if (explicit) 1 else 0;
}

fn endOfLifeReasonJson(allocator: Allocator, reason: CancelReason, alternative_action: bool) !std.json.ObjectMap {
    var result: std.json.ObjectMap = .empty;
    try result.put(allocator, "kind", .{ .integer = switch (reason) {
        .accepted => 0,
        .rejected => 1,
        .ignored => 2,
    } });
    if (reason == .accepted) {
        try result.put(allocator, "alternativeAction", .{ .bool = alternative_action });
    } else if (reason == .ignored) {
        try result.put(allocator, "userTypingDisagreed", .{ .bool = false });
    }
    return result;
}

test "inlineCompletionSession: explicit trigger kind is independent of next-edit request" {
    try std.testing.expectEqual(@as(i64, 0), inlineCompletionTriggerKind(false));
    try std.testing.expectEqual(@as(i64, 1), inlineCompletionTriggerKind(true));
}

test "inlineCompletionSession: snippet insertText has a plain preview instead of being skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"snippet":"fn ${1:name}(${2:value}) {\n\t$0\n}"}
    , .{});
    const text = (try inlineCompletionInsertText(arena.allocator(), value)).?;
    try std.testing.expectEqualStrings("fn name(value) {\n\t\n}", text);
}

test "inlineCompletionSession: default range covers the current word through line end" {
    const TestModel = @import("../../../editor/test/common/port/testSupport.zig").TestModel;
    const allocator = std.testing.allocator;
    var test_model = try TestModel.init(allocator, "hello world", "typescript");
    defer test_model.deinit();
    try std.testing.expectEqual(Range.init(1, 1, 1, 12), getDefaultRange(test_model.model, Position.init(1, 3)));
    try std.testing.expectEqual(Range.init(1, 7, 1, 12), getDefaultRange(test_model.model, Position.init(1, 12)));
}

test "inlineCompletionSession: snippet acceptance starts a real snippet session" {
    const editor_all = @import("../../../editor/editor.all.zig");
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "foo", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const Stub = struct {
        fn enabled(_: *anyopaque) bool {
            return true;
        }
        fn request(_: *anyopaque, _: i64) anyerror!void {}
        fn cancel(_: *anyopaque, _: bool) void {}
        fn accepted(_: *anyopaque) anyerror!void {}
        fn refresh(_: *anyopaque) void {}
        fn detach(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    var queue: @import("../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    var controller: Controller = .{ .editor = editor };
    controller.transport = .{
        .context = &context,
        .window = &queue,
        .enabled = Stub.enabled,
        .request = Stub.request,
        .cancel = Stub.cancel,
        .accepted = Stub.accepted,
        .refresh = Stub.refresh,
        .detach = Stub.detach,
    };
    controller.explicit = true;
    controller.version = editor.model.getVersionId();
    controller.position = editor.modelCursorPosition();
    var session: Session = undefined;
    session.controller = &controller;
    const range = Range.init(1, 1, 1, 4);
    try editor.setCursorPosition(Position.init(1, 4));
    // This is the state right after GhostText.accept inserted the preview.
    try editor.replaceRange(range, "name(value)");
    try session.acceptSnippet("${1:name}(${2:value})", "name(value)", range);
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("name(value)", line.items);
    try std.testing.expect(editor.getContribution(SnippetController2).?.isInSnippet());
}

test "inlineCompletionSession: cancellation maps accepted, rejected and ignored reasons" {
    const editor_all = @import("../../../editor/editor.all.zig");
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "foo", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var controller: Controller = .{ .editor = editor };
    var session: Session = undefined;
    session.controller = &controller;
    session.accepted_suggestion = false;
    session.pending_cancel_reason = null;
    session.shown_version = editor.model.getVersionId();
    const language = editor.model.getLanguageId();
    session.shown_language = language;
    session.pending_cancel_reason = .rejected;
    try std.testing.expectEqual(CancelReason.rejected, session.cancelReason(false));
    session.pending_cancel_reason = .ignored;
    try std.testing.expectEqual(CancelReason.ignored, session.cancelReason(false));
    session.pending_cancel_reason = null;
    session.accepted_suggestion = true;
    try std.testing.expectEqual(CancelReason.accepted, session.cancelReason(true));
    session.accepted_suggestion = false;
    try editor.replaceRange(Range.init(1, 1, 1, 2), "x");
    session.pending_cancel_reason = .ignored;
    try std.testing.expectEqual(CancelReason.ignored, session.cancelReason(false));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const accepted = try endOfLifeReasonJson(arena.allocator(), .accepted, false);
    try std.testing.expectEqual(@as(i64, 0), accepted.get("kind").?.integer);
    try std.testing.expect(accepted.get("userTypingDisagreed") == null);
    try std.testing.expect(!accepted.get("alternativeAction").?.bool);
    const accepted_alternative = try endOfLifeReasonJson(arena.allocator(), .accepted, true);
    try std.testing.expect(accepted_alternative.get("alternativeAction").?.bool);
    const rejected = try endOfLifeReasonJson(arena.allocator(), .rejected, false);
    try std.testing.expectEqual(@as(i64, 1), rejected.get("kind").?.integer);
    const ignored = try endOfLifeReasonJson(arena.allocator(), .ignored, false);
    try std.testing.expectEqual(@as(i64, 2), ignored.get("kind").?.integer);
    try std.testing.expect(!ignored.get("userTypingDisagreed").?.bool);
}

test "inlineCompletionSession: alternative action executes its command with arguments" {
    const Capture = struct {
        id: ?[]const u8 = null,
        args: ?[]const u8 = null,
        fn execute(context: *anyopaque, id: []const u8, args: []const std.json.Value, arena: Allocator) anyerror!?std.json.Value {
            _ = arena;
            const self: *@This() = @ptrCast(@alignCast(context));
            self.id = id;
            if (args.len > 0 and args[0] == .string) self.args = args[0].string;
            return null;
        }
    };
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var capture = Capture{};
    var session: Session = undefined;
    session.accepted_suggestion = false;
    session.accepted_alternative_action = false;
    session.alternative_action_json = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"label":"Rename","command":{"id":"editor.action.inlineSuggest.renameSymbol","title":"Rename","arguments":["source"]}}
    , .{});
    session.command = null;
    session.execute_command = Capture.execute;
    session.host_context = &capture;
    Session.acceptedAlternativeAction(&session);
    try std.testing.expect(session.accepted_suggestion);
    try std.testing.expect(session.accepted_alternative_action);
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.renameSymbol", capture.id.?);
    try std.testing.expectEqualStrings("source", capture.args.?);
}
