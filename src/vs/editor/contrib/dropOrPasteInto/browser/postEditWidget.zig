// Port of `src/vs/editor/contrib/dropOrPasteInto/browser/postEditWidget.ts`.
//
// A one-cell insert button is attached below the tracked edit range.
// The shared action widget lists the available edits. The button keeps
// the edit session while its editor changes views and releases it on
// cursor movement, model change or disposal.
const ui = @import("ui");
const action_list = @import("../../../../platform/actionWidget/browser/actionList.zig");
const action_widget = @import("../../../../platform/actionWidget/browser/actionWidget.zig");
const css = @import("postEditWidget_css.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const views = @import("../../../browser/widget/codeEditor/terminalEditorView.zig");
const browser = @import("../../../browser/editorBrowser.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;

const cancellation = @import("../../../../base/common/cancellation.zig");
const CancellationToken = cancellation.CancellationToken;
const CancellationTokenSource = cancellation.CancellationTokenSource;
const lifecycle = @import("../../../../base/common/lifecycle.zig");
const IDisposable = lifecycle.IDisposable;
const errors = @import("../../../../base/common/errors.zig");
const bulk_edit = @import("../../../browser/services/bulkEditService.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Range = @import("../../../common/core/range.zig").Range;
const model_mod = @import("../../../common/model.zig");
const languages = @import("../../../common/languages.zig");
const compat_edit = @import("edit.zig");
const session_mod = @import("pasteEditSession.zig");

pub const PickerItem = struct {
    id: []const u8 = "",
    label: []const u8,
    description: []const u8 = "",
    edit_index: ?usize = null,
};

pub const PickCompletion = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?usize) void,
};

/// Terminal quick-pick boundary. `show` may complete synchronously or later.
pub const Picker = struct {
    context: *anyopaque,
    show: *const fn (context: *anyopaque, items: []const PickerItem, active_index: usize, completion: PickCompletion) void,
    hide: ?*const fn (context: *anyopaque) void = null,
};

pub const Notification = struct {
    context: *anyopaque,
    err: *const fn (context: *anyopaque, message: []const u8) void,
};

pub const StateListener = struct {
    context: *anyopaque,
    changed: *const fn (context: *anyopaque) void,
};

pub const ApplyCallback = struct {
    context: *anyopaque,
    complete: *const fn (context: *anyopaque, result: anyerror!bulk_edit.IBulkEditResult) void,
};

/// Terminal adaptation of `IBulkEditService.apply(edit, { editor, token })`.
pub const ApplyEditFn = *const fn (
    context: *anyopaque,
    edit: languages.WorkspaceEdit,
    token: CancellationToken,
    callback: ApplyCallback,
) anyerror!?IDisposable;

pub const Host = struct {
    editor: ?*Editor = null,
    context: *anyopaque,
    get_model: *const fn (context: *anyopaque) ?*TextModel,
    focus: *const fn (context: *anyopaque) void,
    watch_editor_state: *const fn (context: *anyopaque, listener: StateListener) anyerror!IDisposable,
    watch_model_content: *const fn (context: *anyopaque, listener: StateListener) anyerror!IDisposable,
    apply_workspace_edit: ApplyEditFn,
    undo: *const fn (context: *anyopaque, model: *TextModel) anyerror!void,
    decoration_owner_id: usize = 0,
    notification: Notification,
    picker: Picker,
    action_widget: action_widget.IActionWidgetService,
};

pub fn EditSet(comptime T: type) type {
    return struct {
        active_edit_index: usize,
        all_edits: []const T,
    };
}

pub fn ResolveCallback(comptime T: type) type {
    return struct {
        context: *anyopaque,
        complete: *const fn (context: *anyopaque, result: anyerror!T) void,
    };
}

pub fn ResolveFn(comptime T: type) type {
    return struct {
        context: *anyopaque,
        resolve: *const fn (
            context: *anyopaque,
            edit: T,
            token: CancellationToken,
            callback: ResolveCallback(T),
        ) anyerror!?IDisposable,
    };
}

pub const ShowCommand = struct {
    id: []const u8,
    label: []const u8,
};

pub const Completion = struct {
    context: *anyopaque,
    complete: *const fn (context: *anyopaque, applied: bool) void,
};

/// Port of `PostEditWidgetManager<T>`. `title_of` and `edit_of` adapt the
/// provider-specific edit wrapper stored by each controller.
pub fn PostEditWidgetManager(
    comptime T: type,
    comptime title_of: fn (T) []const u8,
    comptime edit_of: fn (T) compat_edit.DropOrPasteEdit,
) type {
    return struct {
        const Self = @This();
        pub const Session = session_mod.PasteEditSession(T);
        pub const Set = EditSet(T);

        const Widget = struct {
            manager: *Self,
            range: Range,
            edits: Set,
            ranges: []Range,
            can_show_widget: bool,
            resolve: ResolveFn(T),
            token: CancellationToken,
            session: Session,

            cursor_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
            button: ?*ui.Node = null,

            view: ?*views.IEditorView = null,
            view_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

            fn attach(self: *Widget, editor: *Editor) !void {
                const binding = try views.ViewBinding.ensure(editor);
                self.view_listener = try binding.changed.listenDisposable(self, onView);
                self.cursor_listener = try editor.on_did_change_cursor_position.listenDisposable(self, cursorChanged);
                try onView(binding.view, self);
            }

            fn onView(view: ?*views.IEditorView, self: *Widget) !void {
                if (view == self.view) return;
                if (self.view) |old| try old.removeContentWidget(getId(self));
                self.view = null;
                if (view) |next| try next.addContentWidget(self.interface());
                self.view = view;
            }

            fn interface(self: *Widget) browser.IContentWidget {
                return .{
                    .context = self,
                    .get_id = getId,
                    .get_position = getPosition,
                    .width = width,
                    .height = height,
                    .build = build,
                    .update = update,
                    .on_before_node_removed = onBeforeNodeRemoved,
                    .allow_editor_overflow = true,
                    .suppress_mouse_down = true,
                    .focus_node = focusNode,
                    .is_focused = isFocused,
                };
            }

            fn getId(context: *anyopaque) []const u8 {
                const self: *Widget = @ptrCast(@alignCast(context));
                return self.manager.id;
            }

            fn getPosition(context: *anyopaque) ?browser.IContentWidgetPosition {
                const self: *Widget = @ptrCast(@alignCast(context));
                return .{ .position = self.range.getEndPosition(), .preference = &.{.below} };
            }

            fn width(_: *anyopaque, _: usize) usize {
                return 1;
            }
            fn height(_: *anyopaque) usize {
                return 1;
            }
            fn focusNode(_: *anyopaque) ?*ui.Node {
                return null;
            }
            fn isFocused(_: *anyopaque) bool {
                return false;
            }

            fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
                const self: *Widget = @ptrCast(@alignCast(context));
                const button = try doc.createElement(.button);
                try button.addClass(css.Class.post_edit_widget);
                try button.setAttribute("role", "button");
                try button.setAttribute("aria-label", self.manager.show_command.label);
                try button.setAttribute("title", self.manager.show_command.label);
                _ = try button.appendChild(try doc.createText(self.glyph()));
                try button.addEventListener(.{ .context = self, .mouse_down = onDown, .click = onClick, .mouse_enter = onEnter, .mouse_leave = onLeave });
                self.button = button;
                return button;
            }

            fn onBeforeNodeRemoved(context: *anyopaque) void {
                const self: *Widget = @ptrCast(@alignCast(context));
                self.button = null;
            }

            fn glyph(self: *Widget) []const u8 {
                const icon = @import("../../../../platform/theme/common/iconPresentation.zig").codicon(@import("../../../../base/common/codicons.zig").Codicon.insert, "+");
                return if (self.view.?.themeColors()) |theme| theme.icon(icon) else icon.fallback;
            }

            fn update(context: *anyopaque, _: *ui.Document, button: *ui.Node) !bool {
                const self: *Widget = @ptrCast(@alignCast(context));
                const text = button.firstChild().?;
                const value = self.glyph();
                if (std.mem.eql(u8, text.textData(), value)) return false;
                try text.setTextContent(value);
                return true;
            }

            fn onDown(_: ?*anyopaque, event: *ui.MouseEvent) void {
                event.preventDefault();
                event.stopPropagation();
            }
            fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
                const self: *Widget = @ptrCast(@alignCast(context orelse return));
                event.preventDefault();
                event.stopPropagation();
                self.showSelector();
            }
            fn onEnter(context: ?*anyopaque, event: *ui.MouseEvent) void {
                const self: *Widget = @ptrCast(@alignCast(context orelse return));
                if (self.view) |view| view.layoutContentWidget(self.interface());
                if (event.current_target) |node| node.addClass(css.Class.hover) catch {};
            }
            fn onLeave(context: ?*anyopaque, event: *ui.MouseEvent) void {
                const self: *Widget = @ptrCast(@alignCast(context orelse return));
                if (self.view) |view| view.layoutContentWidget(self.interface());
                if (event.current_target) |node| node.removeClass(css.Class.hover);
            }

            fn cursorChanged(_: @import("../../../common/cursorEvents.zig").ICursorPositionChangedEvent, self: *Widget) !void {
                self.manager.clear();
            }

            fn deinit(self: *Widget) void {
                if (self.cursor_listener) |listener| listener.dispose();
                if (self.view_listener) |listener| listener.dispose();
                if (self.view) |view| view.removeContentWidget(getId(self)) catch {};
                self.manager.host.action_widget.hide(self);
                self.manager.allocator.free(self.ranges);
                self.session.deinit();
                self.manager.allocator.destroy(self);
            }

            fn showSelector(self: *Widget) void {
                const allocator = self.manager.allocator;
                const items = allocator.alloc(action_list.IActionListItem, self.edits.all_edits.len) catch return;
                defer allocator.free(items);
                for (self.edits.all_edits, 0..) |edit, index| {
                    items[index] = .{
                        .kind = .Action,
                        .label = title_of(edit),
                        .item = index,
                        .group = .{ .title = "", .icon = if (index == self.edits.active_edit_index) .check else .blank },
                    };
                }
                const pos = if (self.button) |button| button.boundingRect() else ui.Rect{};
                const service = self.manager.host.action_widget;
                service.show(items, .{ .context = self, .on_hide = onHide, .on_select = onSelect }, .{
                    .x = pos.x.snap() + pos.w.snap(),
                    .y = pos.y.snap() + pos.h.snap(),
                }) catch |err| {
                    const notification = self.manager.host.notification;
                    notification.err(notification.context, @errorName(err));
                };
            }

            fn onHide(context: *anyopaque, _: bool) void {
                const self: *Widget = @ptrCast(@alignCast(context));
                if (self.manager.current == self) self.manager.host.focus(self.manager.host.context);
            }

            fn onSelect(context: *anyopaque, index: usize, _: bool) !void {
                const self: *Widget = @ptrCast(@alignCast(context));
                self.manager.host.action_widget.hide(self);
                self.manager.selectEdit(index);
            }
        };

        const Request = struct {
            manager: *Self,
            allocator: Allocator,
            arena: std.heap.ArenaAllocator,
            ranges: []Range,
            edits: Set,
            version_id: u32,
            can_show_widget: bool,
            resolve: ResolveFn(T),
            token: CancellationToken,
            completion: Completion,
            session: Session,
            cts: CancellationTokenSource,
            token_listener: ?IDisposable = null,
            state_watch: ?IDisposable = null,
            resolve_handle: ?IDisposable = null,
            apply_handle: ?IDisposable = null,
            decoration_ids: []u64 = &.{},
            stage: enum { resolving, applying, done } = .resolving,
            finished: bool = false,
            canceled: bool = false,

            fn start(self: *Request) void {
                const manager = self.manager;
                if (self.ranges.len == 0 or manager.host.get_model(manager.host.context) == null or
                    self.edits.active_edit_index >= self.edits.all_edits.len)
                {
                    self.finish(false);
                    return;
                }

                const child_token = self.cts.token() catch {
                    self.finish(false);
                    return;
                };
                if (child_token.isCancellationRequested()) {
                    self.finish(false);
                    return;
                }
                self.token_listener = child_token.onCancellationRequested(.{
                    .context = self,
                    .callbackFn = Request.cancelListener,
                }) catch null;
                if (self.finished) return;

                // EditorStateCancellationTokenSource watches value and
                // selection while the edit is resolving, then stops watching
                // before the edit is applied.
                self.state_watch = manager.host.watch_editor_state(manager.host.context, .{
                    .context = self,
                    .changed = Request.stateChanged,
                }) catch {
                    self.finish(false);
                    return;
                };
                if (self.finished) return;

                const edit = self.edits.all_edits[self.edits.active_edit_index];
                self.resolve_handle = self.resolve.resolve(self.resolve.context, edit, child_token, .{
                    .context = self,
                    .complete = Request.resolvedCallback,
                }) catch |err| {
                    self.handleError(err);
                    return;
                };
                if (self.finished) return;
                if (self.resolve_handle == null and self.stage == .resolving) {
                    // A native provider must either complete synchronously or
                    // return a request handle that reports completion.
                    self.finish(false);
                }
            }

            fn cancelListener(context: *anyopaque) void {
                const self: *Request = @ptrCast(@alignCast(context));
                self.cancel();
            }

            fn stateChanged(context: *anyopaque) void {
                const self: *Request = @ptrCast(@alignCast(context));
                if (self.finished or self.canceled) return;
                self.canceled = true;
                self.cts.cancel();
                switch (self.stage) {
                    .resolving => {
                        self.disposePending();
                        self.finish(false);
                    },
                    .applying => {
                        if (self.apply_handle) |handle| handle.dispose();
                        self.apply_handle = null;
                        self.finish(false);
                    },
                    .done => {},
                }
            }

            fn cancel(self: *Request) void {
                Request.stateChanged(self);
            }

            fn disposePending(self: *Request) void {
                if (self.state_watch) |watch| watch.dispose();
                self.state_watch = null;
                if (self.resolve_handle) |handle| handle.dispose();
                self.resolve_handle = null;
                if (self.apply_handle) |handle| handle.dispose();
                self.apply_handle = null;
            }

            fn resolvedCallback(context: *anyopaque, result: anyerror!T) void {
                const self: *Request = @ptrCast(@alignCast(context));
                if (self.finished or self.canceled) {
                    if (!self.finished) self.finish(false);
                    return;
                }
                self.resolve_handle = null;
                const edit = result catch |err| {
                    self.handleError(err);
                    return;
                };
                self.stage = .applying;
                if (self.state_watch) |watch| watch.dispose();
                self.state_watch = null;

                const manager = self.manager;
                const model = manager.host.get_model(manager.host.context) orelse {
                    self.finish(false);
                    return;
                };
                if (model.getVersionId() != self.version_id) {
                    self.finish(false);
                    return;
                }
                const combined = compat_edit.createCombinedWorkspaceEdit(
                    self.arena.allocator(),
                    model.uri(),
                    self.ranges,
                    edit_of(edit),
                ) catch |err| {
                    self.handleError(err);
                    return;
                };

                // Track the trigger range across the edit; this is the
                // portable equivalent of upstream's editTrackingDecoration.
                self.decoration_ids = trackRange(model, manager.host.decoration_owner_id, self.ranges[0]) catch &.{};
                const token = self.cts.token() catch {
                    self.removeDecoration(model);
                    self.finish(false);
                    return;
                };
                manager.host.focus(manager.host.context);
                self.apply_handle = manager.host.apply_workspace_edit(manager.host.context, combined, token, .{
                    .context = self,
                    .complete = Request.applyCallback,
                }) catch |err| {
                    self.removeDecoration(model);
                    self.handleError(err);
                    return;
                };
                if (self.finished) return;
                // Bulk edit implementations complete synchronously or later;
                // the callback owns the rest of the flow.
            }

            fn applyCallback(context: *anyopaque, result: anyerror!bulk_edit.IBulkEditResult) void {
                const self: *Request = @ptrCast(@alignCast(context));
                if (self.finished) return;
                self.apply_handle = null;
                const manager = self.manager;
                const model = manager.host.get_model(manager.host.context);
                var edit_range = self.ranges[0];
                if (model) |value| {
                    if (self.decoration_ids.len > 0) {
                        if (value.getDecorationRange(self.decoration_ids[0])) |range| edit_range = range;
                    }
                    self.removeDecoration(value);
                }

                const applied_result = result catch |err| {
                    self.handleError(err);
                    return;
                };
                if (self.canceled) {
                    self.finish(false);
                    return;
                }
                self.stage = .done;
                if (self.can_show_widget and applied_result.is_applied and self.edits.all_edits.len > 1) {
                    manager.show(edit_range, self.ranges, self.edits, self.session.take(), self.can_show_widget, self.resolve, .None);
                }
                self.finish(applied_result.is_applied);
            }

            fn removeDecoration(self: *Request, model: *TextModel) void {
                if (self.decoration_ids.len > 0) {
                    const ids = self.decoration_ids;
                    const removed = model.deltaDecorations(ids, &.{}, self.manager.host.decoration_owner_id) catch &.{};
                    model.getAllocator().free(removed);
                    model.getAllocator().free(ids);
                    self.decoration_ids = &.{};
                }
            }

            fn handleError(self: *Request, err: anyerror) void {
                if (self.finished) return;
                if (errors.isCancellationError(err) or self.canceled) {
                    self.finish(false);
                    return;
                }
                self.manager.host.notification.err(
                    self.manager.host.notification.context,
                    std.fmt.allocPrint(self.arena.allocator(), "Error applying edit: {s}", .{@errorName(err)}) catch "Error applying edit",
                );
                if (self.can_show_widget and self.edits.all_edits.len > 1) {
                    self.manager.show(self.ranges[0], self.ranges, self.edits, self.session.take(), self.can_show_widget, self.resolve, .None);
                }
                self.finish(false);
            }

            fn finish(self: *Request, applied: bool) void {
                if (self.finished) return;
                self.finished = true;
                self.stage = .done;
                self.disposePending();
                if (self.token_listener) |listener| listener.dispose();
                self.token_listener = null;
                self.cts.deinit();
                self.session.deinit();
                self.completion.complete(self.completion.context, applied);
                // Requests are retired rather than freed from their own
                // callback, so a synchronous bulk-edit completion cannot
                // invalidate the request while its caller is still unwinding.
                self.manager.retireRequest(self);
            }
        };

        allocator: Allocator,
        id: []const u8,
        host: Host,
        show_command: ShowCommand,
        current: ?*Widget = null,
        model_watch: ?IDisposable = null,
        retired_requests: std.array_list.Managed(*Request),

        pub fn init(allocator: Allocator, comptime id: []const u8, host: Host, show_command: ShowCommand) Self {
            return .{
                .allocator = allocator,
                .id = "editor.widget.postEditWidget." ++ id,
                .host = host,
                .show_command = show_command,
                .retired_requests = std.array_list.Managed(*Request).init(allocator),
            };
        }

        /// Registers the upstream `onDidChangeModel`/`onDidChangeModelContent`
        /// listener. Must be called once the manager has a stable address.
        pub fn watchModel(self: *Self) !void {
            self.model_watch = try self.host.watch_model_content(self.host.context, .{
                .context = @ptrCast(self),
                .changed = clearOnModelChange,
            });
        }

        fn clearOnModelChange(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.clear();
        }

        pub fn deinit(self: *Self) void {
            self.clear();
            if (self.model_watch) |watch| watch.dispose();
            self.model_watch = null;
            for (self.retired_requests.items) |request| {
                self.allocator.free(request.ranges);
                request.arena.deinit();
                self.allocator.destroy(request);
            }
            self.retired_requests.deinit();
        }

        fn retireRequest(self: *Self, request: *Request) void {
            self.retired_requests.append(request) catch {};
        }

        pub fn applyEditAndShowIfNeeded(
            self: *Self,
            ranges: []const Range,
            edits: Set,
            can_show_widget: bool,
            resolve: ResolveFn(T),
            token: CancellationToken,
            session: Session,
            completion: Completion,
        ) void {
            const request = self.allocator.create(Request) catch {
                var owned = session;
                owned.deinit();
                completion.complete(completion.context, false);
                return;
            };
            const copied_ranges = self.allocator.dupe(Range, ranges) catch {
                self.allocator.destroy(request);
                var owned = session;
                owned.deinit();
                completion.complete(completion.context, false);
                return;
            };
            request.* = .{
                .manager = self,
                .allocator = self.allocator,
                .arena = std.heap.ArenaAllocator.init(self.allocator),
                .ranges = copied_ranges,
                .edits = edits,
                .version_id = if (self.host.get_model(self.host.context)) |model| model.getVersionId() else 0,
                .can_show_widget = can_show_widget,
                .resolve = resolve,
                .token = token,
                .completion = completion,
                .session = session,
                .cts = CancellationTokenSource.initChild(self.allocator, token) catch {
                    self.allocator.free(copied_ranges);
                    self.allocator.destroy(request);
                    var owned = session;
                    owned.deinit();
                    completion.complete(completion.context, false);
                    return;
                },
            };
            request.start();
        }

        pub fn show(
            self: *Self,
            range: Range,
            trigger_ranges: []const Range,
            edits: Set,
            session: Session,
            can_show_widget: bool,
            resolve: ResolveFn(T),
            token: CancellationToken,
        ) void {
            self.clear();
            if (self.host.get_model(self.host.context) == null) {
                var owned = session;
                owned.deinit();
                return;
            }
            const widget = self.allocator.create(Widget) catch {
                var owned = session;
                owned.deinit();
                return;
            };
            const ranges = self.allocator.dupe(Range, trigger_ranges) catch {
                self.allocator.destroy(widget);
                var owned = session;
                owned.deinit();
                return;
            };
            widget.* = .{
                .manager = self,
                .range = range,
                .edits = edits,
                .ranges = ranges,
                .can_show_widget = can_show_widget,
                .resolve = resolve,
                .token = token,
                .session = session,
            };
            if (self.host.editor) |editor| {
                widget.attach(editor) catch {
                    widget.deinit();
                    return;
                };
            }
            self.current = widget;
        }

        pub fn tryShowSelector(self: *Self) void {
            const widget = self.current orelse return;
            widget.showSelector();
        }

        pub fn clear(self: *Self) void {
            if (self.current) |widget| {
                self.current = null;
                widget.deinit();
            }
        }

        pub fn selectEdit(self: *Self, index: usize) void {
            const widget = self.current orelse return;
            if (index == widget.edits.active_edit_index or index >= widget.edits.all_edits.len) return;

            const ranges = self.allocator.dupe(Range, widget.ranges) catch return;
            const edits = widget.edits;
            const can_show = widget.can_show_widget;
            const resolve = widget.resolve;
            const token = widget.token;
            var transferred = widget.session.take();
            self.clear();

            const model = self.host.get_model(self.host.context) orelse {
                self.allocator.free(ranges);
                transferred.deinit();
                return;
            };
            self.host.undo(self.host.context, model) catch |err| {
                self.allocator.free(ranges);
                transferred.deinit();
                const message = std.fmt.allocPrint(self.allocator, "Error undoing edit: {s}", .{@errorName(err)}) catch null;
                defer if (message) |value| self.allocator.free(value);
                self.host.notification.err(
                    self.host.notification.context,
                    message orelse "Error undoing edit",
                );
                return;
            };

            const new_set = Set{ .active_edit_index = index, .all_edits = edits.all_edits };
            const noop = Completion{ .context = @ptrCast(self), .complete = noopComplete };
            self.applyEditAndShowIfNeeded(ranges, new_set, can_show, resolve, token, transferred, noop);
            self.allocator.free(ranges);
        }

        fn noopComplete(_: *anyopaque, _: bool) void {}
    };
}

/// The model keeps the options pointer for the lifetime of the decoration,
/// so the options record must be static (as in snippetSession.zig).
var paste_line_suffix_options: model_mod.ModelDecorationOptions =
    model_mod.ModelDecorationOptions.init("paste-line-suffix", .AlwaysGrowsWhenTypingAtEdges);

fn trackRange(model: *TextModel, owner_id: usize, range: Range) ![]u64 {
    var decorations = [_]model_mod.ModelDeltaDecoration{.{ .range = range, .options = &paste_line_suffix_options }};
    return model.deltaDecorations(&.{}, &decorations, owner_id);
}
