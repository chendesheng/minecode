// Port of `src/vs/editor/contrib/dropOrPasteInto/browser/dropIntoEditorController.ts`.
//
// Terminal adaptations mirror `copyPasteController.zig`: the DOM `DragEvent`,
// tree-item transfer and browser progress UI are replaced by a host-supplied
// `VSDataTransfer` (text and resource/uri-list drops are just mime entries),
// a focus/position callback and the portable post-edit picker. Asynchronous
// provider completion, cancellation, edit sorting and default selection keep
// the upstream order.
const std = @import("std");
const Allocator = std.mem.Allocator;

const cancellation = @import("../../../../base/common/cancellation.zig");
const CancellationToken = cancellation.CancellationToken;
const CancellationTokenSource = cancellation.CancellationTokenSource;
const lifecycle = @import("../../../../base/common/lifecycle.zig");
const IDisposable = lifecycle.IDisposable;
const DisposableStore = lifecycle.DisposableStore;
const data_transfer = @import("../../../../base/common/dataTransfer.zig");
const HierarchicalKind = @import("../../../../base/common/hierarchicalKind.zig").HierarchicalKind;
const languages = @import("../../../common/languages.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const features = @import("../../../common/services/languageFeatures.zig");
const compat_edit = @import("edit.zig");
const session_mod = @import("pasteEditSession.zig");
const post_edit = @import("postEditWidget.zig");

pub const dropAsPreferenceConfig = "editor.dropIntoEditor.preferences";
pub const changeDropTypeCommandId = "editor.changeDropType";
pub const dropWidgetVisibleCtx = "dropWidgetVisible";

pub const DropEditWithProvider = struct {
    edit: languages.DocumentDropEdit,
    provider: languages.DocumentDropEditProvider,

    pub fn title(self: DropEditWithProvider) []const u8 {
        return self.edit.title;
    }

    pub fn yieldMetadata(self: DropEditWithProvider) languages.DropOrPasteEditMetadata {
        return self.edit.yieldMetadata();
    }

    pub fn asDropOrPaste(self: DropEditWithProvider) compat_edit.DropOrPasteEdit {
        return .{ .drop = self.edit };
    }
};

fn dropTitle(edit: DropEditWithProvider) []const u8 {
    return edit.title();
}

fn dropAsDropOrPaste(edit: DropEditWithProvider) compat_edit.DropOrPasteEdit {
    return edit.asDropOrPaste();
}

pub const DropPostManager = post_edit.PostEditWidgetManager(DropEditWithProvider, dropTitle, dropAsDropOrPaste);

pub const DropEditorHost = struct {
    context: *anyopaque,
    get_model: *const fn (context: *anyopaque) ?*TextModel,
    focus: *const fn (context: *anyopaque) void,
    set_position: *const fn (context: *anyopaque, position: Position) anyerror!void,
    show_drop_selector_after_drop: *const fn (context: *anyopaque) bool,
    watch_editor_state: *const fn (context: *anyopaque, listener: post_edit.StateListener) anyerror!IDisposable,
    get_drop_preferences: *const fn (context: *anyopaque, model: *TextModel) []const []const u8,
    post_edit: post_edit.Host,
};

pub const DropOperation = struct {
    controller: *ControllerSession,
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    cts: CancellationTokenSource,
    model: *TextModel,
    version_id: u32,
    position: Position,
    data_transfer: data_transfer.VSDataTransfer,
    state_watch: ?IDisposable = null,
    request: ?*DropEditsRequest = null,
    edit_session: ?session_mod.PasteEditSession(DropEditWithProvider) = null,
    done: bool = false,
    canceled: bool = false,
    retired: bool = false,

    fn create(controller: *ControllerSession, model: *TextModel, position: Position, transfer: *const data_transfer.VSDataTransfer) !*DropOperation {
        const allocator = controller.allocator;
        const operation = try allocator.create(DropOperation);
        errdefer allocator.destroy(operation);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        operation.* = .{
            .controller = controller,
            .allocator = allocator,
            .arena = arena,
            .cts = try CancellationTokenSource.init(allocator),
            .model = model,
            .version_id = model.getVersionId(),
            .position = position,
            .data_transfer = try transfer.clone(allocator),
        };
        operation.state_watch = controller.host.watch_editor_state(controller.host.context, .{
            .context = operation,
            .changed = DropOperation.stateChanged,
        }) catch null;
        return operation;
    }

    fn stateChanged(context: *anyopaque) void {
        const self: *DropOperation = @ptrCast(@alignCast(context));
        self.cancel();
    }

    fn cancel(self: *DropOperation) void {
        if (self.done or self.canceled) return;
        self.canceled = true;
        self.cts.cancel();
        if (self.request) |request| {
            self.request = null;
            request.cancel();
            return;
        }
        self.finish(false);
    }

    fn finish(self: *DropOperation, applied: bool) void {
        if (self.done) return;
        self.done = true;
        const controller = self.controller;
        if (controller.current_drop == self) controller.current_drop = null;
        controller.last_finished = applied;
        self.destroy();
    }

    fn destroy(self: *DropOperation) void {
        if (self.retired) return;
        self.done = true;
        self.retired = true;
        if (self.state_watch) |watch| watch.dispose();
        self.state_watch = null;
        if (self.request) |request| {
            self.request = null;
            request.cancel();
        }
        if (self.edit_session) |*session| session.deinit();
        self.edit_session = null;
        self.data_transfer.deinit();
        self.cts.deinit();
        self.controller.retired_operations.append(self) catch {};
    }

    fn finalize(self: *DropOperation) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn start(self: *DropOperation, providers: []const languages.DocumentDropEditProvider) void {
        if (self.done) return;
        if (self.model.getVersionId() != self.version_id) {
            self.finish(false);
            return;
        }
        if (self.data_transfer.size() == 0) {
            self.finish(false);
            return;
        }
        var filtered = std.array_list.Managed(languages.DocumentDropEditProvider).init(self.arena.allocator());
        for (providers) |provider| {
            if (provider.drop_mime_types) |mime_types| {
                var matches = false;
                for (mime_types) |mime_type| {
                    if (self.data_transfer.matches(self.allocator, mime_type)) {
                        matches = true;
                        break;
                    }
                }
                if (!matches) continue;
            }
            filtered.append(provider) catch {};
        }
        if (filtered.items.len == 0) {
            self.finish(false);
            return;
        }
        self.requestEdits(filtered.items);
    }

    fn requestEdits(self: *DropOperation, providers: []const languages.DocumentDropEditProvider) void {
        const request = DropEditsRequest.create(self.allocator, self, providers) catch {
            self.finish(false);
            return;
        };
        if (self.done) return;
        self.request = request;
        request.start();
    }

    fn onEditsReady(self: *DropOperation, session: session_mod.PasteEditSession(DropEditWithProvider)) void {
        self.request = null;
        if (self.done or self.canceled or self.model.getVersionId() != self.version_id) {
            var owned = session;
            owned.deinit();
            self.finish(false);
            return;
        }
        self.edit_session = session;
        if (session.edits.len == 0) {
            self.finish(false);
            return;
        }
        self.disposeStateWatch();
        const active_index = self.controller.getInitialActiveEditIndex(self.model, session.edits);
        const can_show_widget = self.controller.host.show_drop_selector_after_drop(self.controller.host.context);
        const token = self.cts.token() catch {
            self.finish(false);
            return;
        };
        var edit_session = self.edit_session.?;
        self.edit_session = null;
        const ranges = [_]Range{Range.fromPositions(self.position, self.position)};
        self.controller.post_manager.applyEditAndShowIfNeeded(
            &ranges,
            .{ .active_edit_index = active_index, .all_edits = session.edits },
            can_show_widget,
            .{ .context = self.controller, .resolve = resolveDropEdit },
            token,
            edit_session.take(),
            .{ .context = self, .complete = DropOperation.onPostEditApplied },
        );
        edit_session.deinit();
    }

    fn onPostEditApplied(context: *anyopaque, applied: bool) void {
        const self: *DropOperation = @ptrCast(@alignCast(context));
        if (self.done) return;
        self.edit_session = null;
        self.finish(applied);
    }

    fn disposeStateWatch(self: *DropOperation) void {
        if (self.state_watch) |watch| watch.dispose();
        self.state_watch = null;
    }
};

fn resolveDropEdit(_: *anyopaque, edit: DropEditWithProvider, _: CancellationToken, callback: post_edit.ResolveCallback(DropEditWithProvider)) !?IDisposable {
    callback.complete(callback.context, edit);
    return null;
}

const DropEditsRequest = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    operation: *DropOperation,
    providers: []const languages.DocumentDropEditProvider,
    slots: []Slot,
    remaining: usize,
    handles: std.array_list.Managed(IDisposable),
    store: *DisposableStore,
    store_transferred: bool = false,
    finished: bool = false,
    canceled: bool = false,
    retired: bool = false,

    const Slot = struct {
        request: *DropEditsRequest,
        provider: languages.DocumentDropEditProvider,
        done: bool = false,
        session: ?languages.DocumentDropEditsSession = null,

        fn complete(context: *anyopaque, result: anyerror!?languages.DocumentDropEditsSession) void {
            const self: *Slot = @ptrCast(@alignCast(context));
            const request = self.request;
            const maybe_session = result catch null;
            if (request.canceled or self.done) {
                if (maybe_session) |session| {
                    var owned = session;
                    owned.dispose();
                }
                return;
            }
            self.done = true;
            if (maybe_session) |session| self.session = session;
            request.remaining -= 1;
            if (request.remaining == 0) request.finish();
        }
    };

    fn create(allocator: Allocator, operation: *DropOperation, providers: []const languages.DocumentDropEditProvider) !*DropEditsRequest {
        var request = try allocator.create(DropEditsRequest);
        errdefer allocator.destroy(request);
        const store = try allocator.create(DisposableStore);
        store.* = DisposableStore.init(allocator);
        request.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .operation = operation,
            .providers = providers,
            .slots = &.{},
            .remaining = providers.len,
            .handles = std.array_list.Managed(IDisposable).init(allocator),
            .store = store,
        };
        errdefer {
            request.handles.deinit();
            destroyStore(store);
            request.arena.deinit();
        }
        request.slots = try request.arena.allocator().alloc(Slot, providers.len);
        for (providers, request.slots) |provider, *slot| {
            slot.* = .{ .request = request, .provider = provider };
        }
        return request;
    }

    fn start(self: *DropEditsRequest) void {
        const operation = self.operation;
        const token = operation.cts.token() catch {
            self.cancel();
            return;
        };
        if (token.isCancellationRequested()) {
            self.cancel();
            return;
        }
        const allocator = self.arena.allocator();
        for (self.slots) |*slot| {
            if (self.canceled or self.finished) break;
            const handle = slot.provider.provide_document_drop_edits(
                slot.provider.context,
                allocator,
                operation.model.interface(),
                operation.position,
                &operation.data_transfer,
                token,
                .{ .context = slot, .complete = Slot.complete },
            ) catch |err| blk: {
                Slot.complete(slot, err);
                break :blk null;
            };
            if (!slot.done) {
                if (self.canceled or self.finished) {
                    if (handle) |pending| pending.dispose();
                } else if (handle) |pending| {
                    self.handles.append(pending) catch pending.dispose();
                }
            }
        }
    }

    fn cancel(self: *DropEditsRequest) void {
        if (self.canceled or self.finished) return;
        self.canceled = true;
        self.finished = true;
        self.disposeSessions();
        self.retire();
        self.operation.finish(false);
    }

    fn finish(self: *DropEditsRequest) void {
        if (self.canceled or self.finished) return;
        self.finished = true;
        const operation = self.operation;
        const allocator = self.allocator;
        const arena_allocator = self.arena.allocator();
        for (self.handles.items) |handle| handle.dispose();
        self.handles.clearRetainingCapacity();

        var edits = std.array_list.Managed(DropEditWithProvider).init(arena_allocator);
        for (self.slots) |*slot| {
            if (slot.session) |*session| {
                self.store.add(session.disposable);
                for (session.edits) |edit| edits.append(.{ .edit = edit, .provider = slot.provider }) catch {};
                slot.session = null;
            }
        }
        const sorted = compat_edit.sortEditsByYieldTo(DropEditWithProvider, arena_allocator, edits.items) catch edits.items;
        const owned_edits = allocator.alloc(DropEditWithProvider, sorted.len) catch {
            self.disposeSessions();
            self.retire();
            operation.finish(false);
            return;
        };
        @memcpy(owned_edits, sorted);
        self.store_transferred = true;
        const session = session_mod.PasteEditSession(DropEditWithProvider).init(
            allocator,
            owned_edits,
            IDisposable.from(DisposableStore, self.store, destroyStore),
        );
        operation.request = null;
        operation.onEditsReady(session);
        self.retire();
    }

    fn disposeSessions(self: *DropEditsRequest) void {
        for (self.handles.items) |handle| handle.dispose();
        self.handles.clearRetainingCapacity();
        for (self.slots) |*slot| {
            if (slot.session) |*session| {
                session.dispose();
                slot.session = null;
            }
        }
        if (!self.store_transferred) {
            destroyStore(self.store);
            self.store_transferred = true;
        }
    }

    fn retire(self: *DropEditsRequest) void {
        if (self.retired) return;
        self.retired = true;
        self.operation.controller.retired_requests.append(self) catch {};
    }

    fn finalize(self: *DropEditsRequest) void {
        self.disposeSessions();
        self.handles.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};

const ControllerSession = struct {
    allocator: Allocator,
    host: DropEditorHost,
    language_features: *features.ILanguageFeaturesService,
    post_manager: *DropPostManager,
    current_drop: ?*DropOperation = null,
    last_finished: ?bool = null,
    retired_operations: std.array_list.Managed(*DropOperation),
    retired_requests: std.array_list.Managed(*DropEditsRequest),

    pub fn init(
        allocator: Allocator,
        host: DropEditorHost,
        language_features: *features.ILanguageFeaturesService,
    ) !ControllerSession {
        const post_manager = try allocator.create(DropPostManager);
        errdefer allocator.destroy(post_manager);
        post_manager.* = DropPostManager.init(allocator, "dropIntoEditor", host.post_edit, .{
            .id = changeDropTypeCommandId,
            .label = "Show drop options...",
        });
        errdefer post_manager.deinit();
        try post_manager.watchModel();
        return .{
            .allocator = allocator,
            .host = host,
            .language_features = language_features,
            .post_manager = post_manager,
            .retired_operations = std.array_list.Managed(*DropOperation).init(allocator),
            .retired_requests = std.array_list.Managed(*DropEditsRequest).init(allocator),
        };
    }

    pub fn deinit(self: *ControllerSession) void {
        if (self.current_drop) |operation| {
            self.current_drop = null;
            operation.destroy();
        }
        self.post_manager.deinit();
        self.allocator.destroy(self.post_manager);
        for (self.retired_requests.items) |request| request.finalize();
        self.retired_requests.deinit();
        for (self.retired_operations.items) |operation| operation.finalize();
        self.retired_operations.deinit();
    }

    pub fn finishedDrop(self: *ControllerSession) ?bool {
        if (self.current_drop != null) return null;
        return self.last_finished orelse true;
    }

    pub fn changeDropType(self: *ControllerSession) void {
        self.post_manager.tryShowSelector();
    }

    pub fn clearWidgets(self: *ControllerSession) void {
        self.post_manager.clear();
    }

    pub fn selectDropEdit(self: *ControllerSession, index: usize) void {
        self.post_manager.selectEdit(index);
    }

    pub fn onDropIntoEditor(self: *ControllerSession, position: Position, transfer: *const data_transfer.VSDataTransfer) void {
        if (self.current_drop) |operation| {
            self.current_drop = null;
            operation.cancel();
        }
        const model = self.host.get_model(self.host.context) orelse return;
        self.host.focus(self.host.context);
        self.host.set_position(self.host.context, position) catch return;

        var providers = std.array_list.Managed(languages.DocumentDropEditProvider).init(self.allocator);
        defer providers.deinit();
        const ordered = self.language_features.document_drop_edit_provider.ordered(self.allocator, model, false) catch return;
        defer self.allocator.free(ordered);
        for (ordered) |provider| providers.append(provider) catch return;

        const operation = DropOperation.create(self, model, position, transfer) catch return;
        self.current_drop = operation;
        self.last_finished = null;
        operation.start(providers.items);
    }

    pub fn getInitialActiveEditIndex(self: *ControllerSession, model: *TextModel, edits: []const DropEditWithProvider) usize {
        const preferred = self.host.get_drop_preferences(self.host.context, model);
        for (preferred) |configuration| {
            const desired_kind = HierarchicalKind.init(configuration);
            for (edits, 0..) |edit, index| {
                if (edit.edit.kind) |kind| {
                    if (desired_kind.contains(kind)) return index;
                }
            }
        }
        return 0;
    }
};

fn destroyStore(store: *DisposableStore) void {
    store.deinit();
    store.allocator.destroy(store);
}

// Native clipboard and picker services can detach independently of the
// editor. End their requests on detach, keeping the contribution alive.
pub const DropIntoEditorController = struct {
    pub const ID = "editor.contrib.dropIntoEditorController";
    const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
    pub const Session = ControllerSession;
    editor: *Editor,
    session: ?Session = null,
    services: usize = 0,
    will_change_model: usize = 0,
    did_change_model: usize = 0,
    on_drop_into_editor: usize = 0,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        self.on_drop_into_editor = try editor.on_drop_into_editor.listen(self, drop);
        errdefer editor.on_drop_into_editor.unlisten(self.on_drop_into_editor);
        self.services = try editor.on_did_change_paste_drop_boundary.listen(self, bind);
        errdefer editor.on_did_change_paste_drop_boundary.unlisten(self.services);
        self.will_change_model = try editor.on_will_change_model.listen(self, willChangeModel);
        errdefer editor.on_will_change_model.unlisten(self.will_change_model);
        self.did_change_model = try editor.on_did_change_model.listen(self, didChangeModel);
        errdefer editor.on_did_change_model.unlisten(self.did_change_model);
        try bind({}, self);
        return self;
    }

    fn detach(self: *@This()) void {
        if (self.session) |*current| current.deinit();
        self.session = null;
    }

    fn willChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *@This()) !void {
        self.detach();
    }

    fn didChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *@This()) !void {
        try bind({}, self);
    }

    fn bind(_: void, self: *@This()) !void {
        self.detach();
        if (!self.editor.hasModel()) return;
        const binding = @import("pasteDropHost.zig").Binding.get(self.editor) orelse return;
        self.session = try Session.init(self.editor.allocator, binding.dropEditorHost(), &binding.host.services.language_features);
    }

    fn drop(e: @import("../../../browser/editorBrowser.zig").IEditorDropEvent, self: *@This()) !void {
        if (self.session) |*s| s.onDropIntoEditor(e.position, e.transfer);
    }

    pub fn dispose(self: *@This()) void {
        self.editor.on_will_change_model.unlisten(self.will_change_model);
        self.editor.on_did_change_model.unlisten(self.did_change_model);
        self.editor.on_did_change_paste_drop_boundary.unlisten(self.services);
        self.editor.on_drop_into_editor.unlisten(self.on_drop_into_editor);
        self.detach();
        self.editor.allocator.destroy(self);
    }
};
