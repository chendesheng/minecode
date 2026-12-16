// Port of `src/vs/editor/contrib/dropOrPasteInto/browser/copyPasteController.ts`.
//
// Terminal adaptations:
//  * The browser clipboard events (`onWillCopy`/`onWillPaste`, `DataTransfer`,
//    `ClipboardEvent`) are replaced by `ClipboardCopyEvent`/`ClipboardPasteEvent`
//    values supplied by the TUI host. The host also supplies editor focus,
//    selection snapshots, paste triggering, state watching and clipboard
//    metadata writes; no DOM or `codeEditorWidgetTerminal` dependency is
//    introduced here.
//  * Upstream's static current-copy-operation is passed in as an explicit
//    `CopyPasteControllerShared` so the portable code has no hidden global
//    state (one shared instance is owned by the workbench composition).
//  * `finishedPaste()` is synchronous: it returns `null` while a paste is
//    pending and the applied result once the asynchronous provider chain has
//    completed. Tests drive provider continuations explicitly.
//  * The inline progress manager is browser UI only. The post-edit widget is
//    represented by `postEditWidget.zig`'s picker/notification callbacks.
const std = @import("std");
const Allocator = std.mem.Allocator;

const cancellation = @import("../../../../base/common/cancellation.zig");
const CancellationToken = cancellation.CancellationToken;
const CancellationTokenSource = cancellation.CancellationTokenSource;
const lifecycle = @import("../../../../base/common/lifecycle.zig");
const IDisposable = lifecycle.IDisposable;
const DisposableStore = lifecycle.DisposableStore;
const data_transfer = @import("../../../../base/common/dataTransfer.zig");
const mime = @import("../../../../base/common/mime.zig");
const HierarchicalKind = @import("../../../../base/common/hierarchicalKind.zig").HierarchicalKind;
const languages = @import("../../../common/languages.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Selection = @import("../../../common/core/selection.zig").Selection;
const Range = @import("../../../common/core/range.zig").Range;
const Position = @import("../../../common/core/position.zig").Position;
const features = @import("../../../common/services/languageFeatures.zig");
const compat_edit = @import("edit.zig");
const session_mod = @import("pasteEditSession.zig");
const post_edit = @import("postEditWidget.zig");

pub const changePasteTypeCommandId = "editor.changePasteType";
pub const pasteAsCommandId = "editor.action.pasteAs";
pub const pasteAsPreferenceConfig = "editor.pasteAs.preferences";
pub const pasteWidgetVisibleCtx = "pasteWidgetVisible";

pub const vscodeClipboardMime = "application/vnd.code.copymetadata";

/// Port of the native `PastePayload` handed back to the editor's default paste
/// handler.
pub const PastePayload = struct {
    text: []const u8,
    paste_on_new_line: bool = false,
    multicursor_text: ?[]const u8 = null,
    is_block: bool = false,
    mode: ?[]const u8 = null,
};

pub const ClipboardPasteMetadata = @import("../../../browser/editorBrowser.zig").ClipboardPasteMetadata;
pub const ClipboardCopyEvent = @import("../../../browser/editorBrowser.zig").ClipboardCopyEvent;
pub const ClipboardPasteEvent = @import("../../../browser/editorBrowser.zig").ClipboardPasteEvent;

pub const PastePreference = union(enum) {
    only: HierarchicalKind,
    preferences: []const HierarchicalKind,
    provider_id: []const u8,
};

pub const ConfigureDefaultAction = struct {
    context: *anyopaque,
    label: []const u8,
    run: *const fn (context: *anyopaque) anyerror!void,
};

/// Port of `PasteEditWithProvider`.
pub const PasteEditWithProvider = struct {
    edit: languages.DocumentPasteEdit,
    provider: languages.DocumentPasteEditProvider,

    pub fn title(self: PasteEditWithProvider) []const u8 {
        return self.edit.title;
    }

    pub fn yieldMetadata(self: PasteEditWithProvider) languages.DropOrPasteEditMetadata {
        return self.edit.yieldMetadata();
    }

    pub fn asDropOrPaste(self: PasteEditWithProvider) compat_edit.DropOrPasteEdit {
        return .{ .paste = self.edit };
    }
};

fn pasteTitle(edit: PasteEditWithProvider) []const u8 {
    return edit.title();
}

fn pasteAsDropOrPaste(edit: PasteEditWithProvider) compat_edit.DropOrPasteEdit {
    return edit.asDropOrPaste();
}

pub const PastePostManager = post_edit.PostEditWidgetManager(PasteEditWithProvider, pasteTitle, pasteAsDropOrPaste);

pub const PasteEditorHost = struct {
    context: *anyopaque,
    has_text_focus: *const fn (context: *anyopaque) bool,
    get_model: *const fn (context: *anyopaque) ?*TextModel,
    get_selections: *const fn (context: *anyopaque, allocator: Allocator) anyerror![]Selection,
    is_read_only: *const fn (context: *anyopaque) bool,
    is_paste_as_enabled: *const fn (context: *anyopaque) bool,
    show_paste_selector_after_paste: *const fn (context: *anyopaque) bool,
    focus: *const fn (context: *anyopaque) void,
    trigger_paste: *const fn (context: *anyopaque, payload: PastePayload) anyerror!void,
    watch_editor_state: *const fn (context: *anyopaque, listener: post_edit.StateListener) anyerror!IDisposable,
    execute_command: *const fn (context: *anyopaque, command_id: []const u8) anyerror!void,
    write_clipboard_metadata: *const fn (context: *anyopaque, mime_type: []const u8, value: []const u8) anyerror!void,
    clear_clipboard_internal_state: *const fn (context: *anyopaque) void,
    get_paste_as_preferences: *const fn (context: *anyopaque, model: *TextModel) []const []const u8,
    post_edit: post_edit.Host,
};

pub const PastePayloadMetadata = struct {
    multicursor_text: ?[]const u8 = null,
    paste_on_new_line: bool = false,
    is_block: bool = false,
    mode: ?[]const u8 = null,
};

const CopyMetadataJson = struct {
    id: ?[]const u8 = null,
    providerCopyMimeTypes: ?[]const []const u8 = null,
    defaultPastePayload: ?DefaultPayloadJson = null,

    const DefaultPayloadJson = struct {
        multicursorText: ?[]const u8 = null,
        pasteOnNewLine: bool = false,
        isBlock: bool = false,
        mode: ?[]const u8 = null,
    };
};

pub const CopyMetadata = struct {
    id: ?[]const u8 = null,
    provider_copy_mime_types: ?[]const []const u8 = null,
    default_paste_payload: PastePayloadMetadata = .{},
};

const CopyWaiter = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque) void,
};

const CopyOperation = struct {
    allocator: Allocator,
    provider_mime_types: []const []const u8,
    result: ?data_transfer.VSDataTransfer = null,
    done: bool = false,
    canceled: bool = false,
    pending: ?IDisposable = null,
    waiters: std.ArrayList(CopyWaiter),

    fn create(allocator: Allocator, provider_mime_types: []const []const u8) !*CopyOperation {
        const self = try allocator.create(CopyOperation);
        self.* = .{
            .allocator = allocator,
            .provider_mime_types = provider_mime_types,
            .waiters = .empty,
        };
        return self;
    }

    fn destroy(self: *CopyOperation) void {
        self.canceled = true;
        if (self.pending) |pending| pending.dispose();
        self.pending = null;
        if (self.result) |*result| result.deinit();
        self.waiters.deinit(self.allocator);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn complete(self: *CopyOperation, result: anyerror!?data_transfer.VSDataTransfer) void {
        const maybe_transfer = result catch null;
        if (self.canceled or self.done) {
            if (maybe_transfer) |transfer| {
                var owned = transfer;
                owned.deinit();
            }
            return;
        }
        self.pending = null;
        self.done = true;
        if (maybe_transfer) |transfer| self.result = transfer;
        self.notifyWaiters();
    }

    fn notifyWaiters(self: *CopyOperation) void {
        var waiters = self.waiters;
        self.waiters = .empty;
        defer waiters.deinit(self.allocator);
        for (waiters.items) |waiter| waiter.notify(waiter.context);
    }

    fn addWaiter(self: *CopyOperation, waiter: CopyWaiter) !void {
        try self.waiters.append(self.allocator, waiter);
    }

    fn removeWaiter(self: *CopyOperation, waiter: CopyWaiter) void {
        for (self.waiters.items, 0..) |existing, index| {
            if (existing.context == waiter.context and existing.notify == waiter.notify) {
                _ = self.waiters.orderedRemove(index);
                return;
            }
        }
    }
};

const CurrentCopyOperation = struct {
    handle: []u8,
    operations: []*CopyOperation,
    ranges: []Range,
    base_transfer: data_transfer.VSDataTransfer,
};

pub const CopyPasteControllerShared = struct {
    allocator: Allocator,
    current_copy_operation: ?CurrentCopyOperation = null,
    configure_default_action: ?ConfigureDefaultAction = null,

    pub fn init(allocator: Allocator) CopyPasteControllerShared {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CopyPasteControllerShared) void {
        self.clearCurrentCopy();
    }

    fn clearCurrentCopy(self: *CopyPasteControllerShared) void {
        if (self.current_copy_operation) |*current| {
            for (current.operations) |operation| operation.destroy();
            self.allocator.free(current.operations);
            self.allocator.free(current.ranges);
            current.base_transfer.deinit();
            self.allocator.free(current.handle);
            self.current_copy_operation = null;
        }
    }
};

const MergeWaiter = struct {
    operation: *PasteOperation,
    copy_operation: *CopyOperation,

    fn notify(context: *anyopaque) void {
        const self: *MergeWaiter = @ptrCast(@alignCast(context));
        self.operation.onCopyDone(self);
    }
};

const PasteEditsRequest = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    operation: *PasteOperation,
    providers: []const languages.DocumentPasteEditProvider,
    slots: []Slot,
    remaining: usize,
    context: languages.DocumentPasteContext,
    handles: std.array_list.Managed(IDisposable),
    store: *DisposableStore,
    store_transferred: bool = false,
    finished: bool = false,
    canceled: bool = false,
    retired: bool = false,

    const Slot = struct {
        request: *PasteEditsRequest,
        provider: languages.DocumentPasteEditProvider,
        done: bool = false,
        session: ?languages.DocumentPasteEditsSession = null,

        fn complete(context: *anyopaque, result: anyerror!?languages.DocumentPasteEditsSession) void {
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

    fn create(
        allocator: Allocator,
        operation: *PasteOperation,
        providers: []const languages.DocumentPasteEditProvider,
        context: languages.DocumentPasteContext,
    ) !*PasteEditsRequest {
        var request = try allocator.create(PasteEditsRequest);
        errdefer allocator.destroy(request);
        request.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .operation = operation,
            .providers = providers,
            .slots = &.{},
            .remaining = providers.len,
            .context = context,
            .handles = std.array_list.Managed(IDisposable).init(allocator),
            .store = try createSessionStore(allocator),
        };
        errdefer {
            request.handles.deinit();
            destroySessionStore(request.store);
            request.arena.deinit();
        }
        const arena_allocator = request.arena.allocator();
        request.slots = try arena_allocator.alloc(Slot, providers.len);
        for (providers, request.slots) |provider, *slot| {
            slot.* = .{ .request = request, .provider = provider };
        }
        return request;
    }

    fn start(self: *PasteEditsRequest) void {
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
        const ranges = operation.ranges;
        for (self.slots) |*slot| {
            if (self.canceled or self.finished) break;
            if (slot.provider.provide_document_paste_edits) |provide| {
                const handle = provide(
                    slot.provider.context,
                    allocator,
                    operation.model.interface(),
                    ranges,
                    &operation.data_transfer,
                    self.context,
                    token,
                    .{ .context = slot, .complete = Slot.complete },
                ) catch |err| blk: {
                    Slot.complete(slot, err);
                    break :blk null;
                };
                if (!slot.done) {
                    if (self.canceled) {
                        if (handle) |pending| pending.dispose();
                    } else {
                        if (handle) |pending| {
                            self.handles.append(pending) catch pending.dispose();
                        }
                    }
                }
            } else {
                Slot.complete(slot, null);
            }
        }
    }

    fn cancel(self: *PasteEditsRequest) void {
        if (self.canceled or self.finished) return;
        self.canceled = true;
        self.finished = true;
        self.disposeSessions();
        self.retire();
        self.operation.onRequestCanceled();
    }

    fn finish(self: *PasteEditsRequest) void {
        if (self.canceled or self.finished) return;
        self.finished = true;
        const operation = self.operation;
        const allocator = self.allocator;
        const arena_allocator = self.arena.allocator();
        // Completed provider requests can release their cancellation handles.
        for (self.handles.items) |handle| handle.dispose();
        self.handles.clearRetainingCapacity();

        var edits = std.array_list.Managed(PasteEditWithProvider).init(arena_allocator);
        for (self.slots) |*slot| {
            if (slot.session) |*session| {
                self.store.add(session.disposable);
                for (session.edits) |edit| {
                    edits.append(.{ .edit = edit, .provider = slot.provider }) catch {};
                }
                slot.session = null;
            }
        }
        // Filter by the requested kind after every provider has completed.
        var filtered = std.array_list.Managed(PasteEditWithProvider).init(arena_allocator);
        for (edits.items) |edit| {
            if (self.context.only) |only| {
                if (!only.contains(edit.edit.kind)) continue;
            }
            filtered.append(edit) catch {};
        }
        const sorted = compat_edit.sortEditsByYieldTo(PasteEditWithProvider, arena_allocator, filtered.items) catch filtered.items;
        const owned_edits = allocator.alloc(PasteEditWithProvider, sorted.len) catch {
            self.disposeSessions();
            self.retire();
            operation.onRequestCanceled();
            return;
        };
        @memcpy(owned_edits, sorted);

        self.store_transferred = true;
        const session = session_mod.PasteEditSession(PasteEditWithProvider).init(
            allocator,
            owned_edits,
            IDisposable.from(DisposableStore, self.store, destroySessionStoreDisposable),
        );
        operation.request = null;
        operation.onEditsReady(session);
        self.retire();
    }

    fn disposeSessions(self: *PasteEditsRequest) void {
        for (self.handles.items) |handle| handle.dispose();
        self.handles.clearRetainingCapacity();
        for (self.slots) |*slot| {
            if (slot.session) |*session| {
                session.dispose();
                slot.session = null;
            }
        }
        if (!self.store_transferred) {
            destroySessionStoreDisposable(self.store);
            self.store_transferred = true;
        }
    }

    /// Requests are retired instead of freed from their own callback, so a
    /// synchronous provider completion cannot invalidate the request while
    /// `start` or a caller is still on the stack.
    fn retire(self: *PasteEditsRequest) void {
        if (self.retired) return;
        self.retired = true;
        self.operation.controller.retired_requests.append(self) catch {};
    }

    fn finalize(self: *PasteEditsRequest) void {
        self.disposeSessions();
        self.handles.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn createSessionStore(allocator: Allocator) !*DisposableStore {
        const store = try allocator.create(DisposableStore);
        store.* = DisposableStore.init(allocator);
        return store;
    }

    fn destroySessionStore(store: *DisposableStore) void {
        store.deinit();
        store.allocator.destroy(store);
    }

    fn destroySessionStoreDisposable(store: *DisposableStore) void {
        destroySessionStore(store);
    }
};

const PickRequest = struct {
    operation: *PasteOperation,
    items: []post_edit.PickerItem,

    fn complete(context: *anyopaque, index: ?usize) void {
        const self: *PickRequest = @ptrCast(@alignCast(context));
        const operation = self.operation;
        if (operation.done) return;
        operation.pick_shown = false;
        const selected = index orelse {
            operation.finish(false);
            return;
        };
        if (selected < operation.pick_edit_count) {
            operation.applyPickedEdit(selected);
            return;
        }
        // Configure default paste action item.
        if (operation.controller.shared.configure_default_action) |action| {
            action.run(action.context) catch {};
        }
        operation.finish(false);
    }
};

const PasteOperation = struct {
    controller: *ControllerSession,
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    cts: CancellationTokenSource,
    model: *TextModel,
    version_id: u32,
    selections: []Selection,
    ranges: []Range,
    data_transfer: data_transfer.VSDataTransfer,
    metadata: ?CopyMetadata = null,
    preferred: ?PastePreference = null,
    all_providers: []languages.DocumentPasteEditProvider = &.{},
    edit_session: ?session_mod.PasteEditSession(PasteEditWithProvider) = null,
    state_watch: ?IDisposable = null,
    request: ?*PasteEditsRequest = null,
    merge_ops: []*CopyOperation = &.{},
    merge_waiters: []*MergeWaiter = &.{},
    pending_merges: usize = 0,
    apply_handle: ?IDisposable = null,
    pick_edit_count: usize = 0,
    pick_shown: bool = false,
    done: bool = false,
    canceled: bool = false,
    retired: bool = false,
    kind: enum { paste_inline, pick } = .paste_inline,

    fn create(controller: *ControllerSession, model: *TextModel, selections: []const Selection, transfer: *const data_transfer.VSDataTransfer) !*PasteOperation {
        const allocator = controller.allocator;
        const operation = try allocator.create(PasteOperation);
        errdefer allocator.destroy(operation);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            var owned_arena = arena;
            owned_arena.deinit();
        }
        const arena_allocator = arena.allocator();
        const ranges = try arena_allocator.alloc(Range, selections.len);
        for (selections, ranges) |selection, *range| {
            range.* = Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
        }
        operation.* = .{
            .controller = controller,
            .allocator = allocator,
            .arena = arena,
            .cts = try CancellationTokenSource.init(allocator),
            .model = model,
            .version_id = model.getVersionId(),
            .selections = try arena_allocator.dupe(Selection, selections),
            .ranges = ranges,
            .data_transfer = try transfer.clone(allocator),
        };
        operation.state_watch = controller.host.watch_editor_state(controller.host.context, .{
            .context = operation,
            .changed = PasteOperation.stateChanged,
        }) catch null;
        return operation;
    }

    fn destroy(self: *PasteOperation) void {
        if (self.retired) return;
        self.done = true;
        self.retired = true;
        if (self.state_watch) |watch| watch.dispose();
        self.state_watch = null;
        if (self.request) |request| {
            self.request = null;
            request.cancel();
        }
        if (self.apply_handle) |handle| handle.dispose();
        self.apply_handle = null;
        if (self.pick_shown) {
            self.pick_shown = false;
            if (self.controller.host.post_edit.picker.hide) |hide| hide(self.controller.host.post_edit.picker.context);
        }
        if (self.edit_session) |*session| session.deinit();
        self.edit_session = null;
        self.data_transfer.deinit();
        self.cts.deinit();
        self.controller.retired_operations.append(self) catch {};
    }

    /// Releases the arena and struct once the controller shuts down. Deferred
    /// from `destroy` so synchronous callbacks may still unwind safely.
    fn finalize(self: *PasteOperation) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn stateChanged(context: *anyopaque) void {
        const self: *PasteOperation = @ptrCast(@alignCast(context));
        self.cancel();
    }

    fn cancel(self: *PasteOperation) void {
        if (self.done or self.canceled) return;
        self.canceled = true;
        self.cts.cancel();
        for (self.merge_waiters) |waiter| waiter.copy_operation.removeWaiter(.{
            .context = waiter,
            .notify = MergeWaiter.notify,
        });
        if (self.request) |request| {
            self.request = null;
            request.cancel();
            return;
        }
        if (self.apply_handle) |handle| {
            self.apply_handle = null;
            handle.dispose();
        }
        self.finish(false);
    }

    fn onRequestCanceled(self: *PasteOperation) void {
        self.finish(false);
    }

    fn finish(self: *PasteOperation, applied: bool) void {
        if (self.done) return;
        self.done = true;
        const controller = self.controller;
        if (controller.current_paste == self) controller.current_paste = null;
        controller.last_finished = applied;
        self.destroy();
    }

    fn setMetadata(self: *PasteOperation, metadata: ?CopyMetadata) !void {
        const managed = metadata orelse return;
        const allocator = self.arena.allocator();
        var copy = managed;
        if (managed.id) |value| copy.id = try allocator.dupe(u8, value);
        if (managed.provider_copy_mime_types) |types| {
            const duplicated = try allocator.alloc([]const u8, types.len);
            for (types, duplicated) |mime_type, *out| out.* = try allocator.dupe(u8, mime_type);
            copy.provider_copy_mime_types = duplicated;
        }
        if (managed.default_paste_payload.multicursor_text) |value| {
            copy.default_paste_payload.multicursor_text = try allocator.dupe(u8, value);
        }
        if (managed.default_paste_payload.mode) |value| {
            copy.default_paste_payload.mode = try allocator.dupe(u8, value);
        }
        self.metadata = copy;
    }

    fn setPreferred(self: *PasteOperation, preferred: ?PastePreference) !void {
        const value = preferred orelse return;
        const allocator = self.arena.allocator();
        self.preferred = switch (value) {
            .only => |kind| .{ .only = HierarchicalKind.init(try allocator.dupe(u8, kind.value)) },
            .preferences => |preferences| blk: {
                const duplicated = try allocator.alloc(HierarchicalKind, preferences.len);
                for (preferences, duplicated) |kind, *out| out.* = HierarchicalKind.init(try allocator.dupe(u8, kind.value));
                break :blk .{ .preferences = duplicated };
            },
            .provider_id => |id| .{ .provider_id = try allocator.dupe(u8, id) },
        };
    }

    fn startInline(self: *PasteOperation, providers: []const languages.DocumentPasteEditProvider) void {
        self.kind = .paste_inline;
        self.all_providers = self.arena.allocator().dupe(languages.DocumentPasteEditProvider, providers) catch {
            self.finish(false);
            return;
        };
        if (self.done) return;
        self.mergeCopyData();
    }

    fn startPick(self: *PasteOperation, providers: []const languages.DocumentPasteEditProvider, preferred: ?PastePreference) void {
        _ = preferred;
        self.kind = .pick;
        self.all_providers = self.arena.allocator().dupe(languages.DocumentPasteEditProvider, providers) catch {
            self.finish(false);
            return;
        };
        if (self.done) return;
        self.mergeCopyData();
    }

    fn mergeCopyData(self: *PasteOperation) void {
        if (self.metadata) |metadata| {
            if (metadata.id) |handle| {
                if (self.controller.shared.current_copy_operation) |current| {
                    if (std.mem.eql(u8, current.handle, handle)) {
                        var selected = std.array_list.Managed(*CopyOperation).init(self.arena.allocator());
                        for (current.operations) |copy_operation| {
                            if (self.shouldMerge(copy_operation)) selected.append(copy_operation) catch {};
                        }
                        self.merge_ops = selected.items;
                        var waiters = std.array_list.Managed(*MergeWaiter).init(self.arena.allocator());
                        for (self.merge_ops) |copy_operation| {
                            if (copy_operation.done) continue;
                            const waiter = self.arena.allocator().create(MergeWaiter) catch continue;
                            waiter.* = .{ .operation = self, .copy_operation = copy_operation };
                            copy_operation.addWaiter(.{ .context = waiter, .notify = MergeWaiter.notify }) catch continue;
                            waiters.append(waiter) catch {};
                            self.pending_merges += 1;
                        }
                        self.merge_waiters = waiters.items;
                        if (self.pending_merges > 0) return;
                    }
                }
            }
        }
        self.mergeCopyResults();
        self.afterMerge();
    }

    fn shouldMerge(self: *PasteOperation, copy_operation: *CopyOperation) bool {
        for (self.all_providers) |provider| {
            for (provider.paste_mime_types) |pattern| {
                if (data_transfer.matchesMimeType(self.allocator, pattern, copy_operation.provider_mime_types)) return true;
            }
        }
        return false;
    }

    fn onCopyDone(self: *PasteOperation, waiter: *MergeWaiter) void {
        _ = waiter;
        if (self.done) return;
        if (self.pending_merges > 0) self.pending_merges -= 1;
        if (self.pending_merges == 0) {
            self.mergeCopyResults();
            self.afterMerge();
        }
    }

    fn mergeCopyResults(self: *PasteOperation) void {
        // Values from higher priority providers overwrite lower priority ones,
        // so merge in reverse order.
        var index = self.merge_ops.len;
        while (index > 0) {
            index -= 1;
            const copy_operation = self.merge_ops[index];
            if (copy_operation.result) |result| {
                var iterator = result.entries();
                while (iterator.next()) |entry| {
                    self.data_transfer.replace(entry.mime, entry.item) catch {};
                }
            }
        }
    }

    fn afterMerge(self: *PasteOperation) void {
        if (self.done or self.canceled) return;
        if (self.model.getVersionId() != self.version_id) {
            self.finish(false);
            return;
        }
        if (self.kind == .paste_inline) {
            self.afterMergeInline();
        } else {
            self.afterMergePick();
        }
    }

    fn supportedProviders(self: *PasteOperation, preference: ?PastePreference) ![]languages.DocumentPasteEditProvider {
        var result = std.array_list.Managed(languages.DocumentPasteEditProvider).init(self.arena.allocator());
        for (self.all_providers) |provider| {
            if (!self.isSupportedPasteProvider(provider, preference)) continue;
            try result.append(provider);
        }
        return try result.toOwnedSlice();
    }

    fn isSupportedPasteProvider(self: *PasteOperation, provider: languages.DocumentPasteEditProvider, preference: ?PastePreference) bool {
        var matches = false;
        for (provider.paste_mime_types) |pattern| {
            if (self.data_transfer.matches(self.allocator, pattern)) {
                matches = true;
                break;
            }
        }
        if (!matches) return false;
        if (preference) |value| return self.controller.providerMatchesPreference(provider, value);
        return true;
    }

    fn afterMergeInline(self: *PasteOperation) void {
        const providers = self.supportedProviders(null) catch {
            self.finish(false);
            return;
        };
        if (self.done) return;
        if (providers.len == 0 or (providers.len == 1 and self.controller.isDefaultTextProvider(providers[0]))) {
            self.applyDefaultPasteHandler();
            return;
        }
        const context = languages.DocumentPasteContext{ .trigger_kind = .Automatic };
        self.requestEdits(providers, context);
    }

    fn afterMergePick(self: *PasteOperation) void {
        const providers = self.supportedProviders(self.preferred) catch {
            self.finish(false);
            return;
        };
        if (self.done) return;
        if (providers.len == 0) {
            if (self.preferred) |preference| self.controller.showPasteAsNoEditMessage(self.selections, preference);
            self.finish(false);
            return;
        }
        const context = languages.DocumentPasteContext{
            .trigger_kind = .PasteAs,
            .only = if (self.preferred) |preference| switch (preference) {
                .only => |kind| kind,
                else => null,
            } else null,
        };
        self.requestEdits(providers, context);
    }

    fn requestEdits(self: *PasteOperation, providers: []const languages.DocumentPasteEditProvider, context: languages.DocumentPasteContext) void {
        const request = PasteEditsRequest.create(self.allocator, self, providers, context) catch {
            self.finish(false);
            return;
        };
        if (self.done) return;
        self.request = request;
        request.start();
    }

    fn onEditsReady(self: *PasteOperation, session: session_mod.PasteEditSession(PasteEditWithProvider)) void {
        self.request = null;
        if (self.done or self.canceled or self.model.getVersionId() != self.version_id) {
            var owned = session;
            owned.deinit();
            self.finish(false);
            return;
        }
        self.edit_session = session;
        if (self.kind == .paste_inline) {
            self.onInlineEditsReady();
        } else {
            self.onPickEditsReady();
        }
    }

    fn onInlineEditsReady(self: *PasteOperation) void {
        if (self.model.getVersionId() != self.version_id) {
            self.finish(false);
            return;
        }
        const edits = self.edit_session.?.edits;
        if (edits.len == 1 and self.controller.isDefaultTextProvider(edits[0].provider)) {
            self.applyDefaultPasteHandler();
            return;
        }
        if (edits.len == 0) {
            self.applyDefaultPasteHandler();
            return;
        }

        self.disposeStateWatch();
        const active_index = self.controller.getInitialActiveEditIndex(self.model, edits);
        const can_show_widget = self.controller.host.show_paste_selector_after_paste(self.controller.host.context);
        const token = self.cts.token() catch {
            self.finish(false);
            return;
        };
        const completion = post_edit.Completion{ .context = self, .complete = PasteOperation.onPostEditApplied };
        var session = self.edit_session.?;
        self.edit_session = null;
        self.controller.post_manager.applyEditAndShowIfNeeded(
            self.ranges,
            .{ .active_edit_index = active_index, .all_edits = edits },
            can_show_widget,
            self.resolveFunction(),
            token,
            session.take(),
            completion,
        );
        session.deinit();
    }

    fn onPickEditsReady(self: *PasteOperation) void {
        const edits = self.edit_session.?.edits;
        const filtered = self.filterByPreference(edits);
        if (filtered.len == 0) {
            if (self.preferred) |preference| self.controller.showPasteAsNoEditMessage(self.selections, preference);
            self.finish(false);
            return;
        }
        if (self.preferred != null) {
            self.applyPickedEdit(0);
            return;
        }

        const allocator = self.arena.allocator();
        const configure_count: usize = if (self.controller.shared.configure_default_action != null) 1 else 0;
        const items = allocator.alloc(post_edit.PickerItem, filtered.len + configure_count) catch {
            self.finish(false);
            return;
        };
        for (filtered, 0..) |edit, index| {
            items[index] = .{
                .label = edit.edit.title,
                .description = edit.edit.kind.value,
                .edit_index = index,
            };
        }
        if (configure_count == 1) {
            const action = self.controller.shared.configure_default_action.?;
            items[filtered.len] = .{ .id = "editor.pasteAs.default", .label = action.label };
        }
        self.pick_edit_count = filtered.len;
        self.pick_shown = true;
        const pick = allocator.create(PickRequest) catch {
            self.finish(false);
            return;
        };
        pick.* = .{ .operation = self, .items = items };
        self.controller.host.post_edit.picker.show(
            self.controller.host.post_edit.picker.context,
            items,
            0,
            .{ .context = pick, .complete = PickRequest.complete },
        );
    }

    fn filterByPreference(self: *PasteOperation, edits: []const PasteEditWithProvider) []const PasteEditWithProvider {
        const preference = self.preferred orelse return edits;
        var result = std.array_list.Managed(PasteEditWithProvider).init(self.arena.allocator());
        for (edits) |edit| {
            const matches = switch (preference) {
                .only => |kind| kind.contains(edit.edit.kind),
                .preferences => |preferences| blk: {
                    var found = false;
                    for (preferences) |kind| {
                        if (kind.contains(edit.edit.kind)) {
                            found = true;
                            break;
                        }
                    }
                    break :blk found;
                },
                .provider_id => |id| edit.provider.id != null and std.mem.eql(u8, edit.provider.id.?, id),
            };
            if (matches) result.append(edit) catch {};
        }
        return result.items;
    }

    fn applyPickedEdit(self: *PasteOperation, index: usize) void {
        if (self.model.getVersionId() != self.version_id) {
            self.finish(false);
            return;
        }
        const edits = self.edit_session.?.edits;
        // `filterByPreference` may reorder relative to the picker; rebuild the
        // filtered list in the same order the picker displayed it.
        const filtered = self.filterByPreference(edits);
        if (index >= filtered.len) {
            self.finish(false);
            return;
        }
        self.disposeStateWatch();
        const edit = filtered[index];
        const combined = compat_edit.createCombinedWorkspaceEdit(
            self.arena.allocator(),
            self.model.uri(),
            self.ranges,
            edit.asDropOrPaste(),
        ) catch {
            self.finish(false);
            return;
        };
        const token = self.cts.token() catch {
            self.finish(false);
            return;
        };
        const apply_host = self.controller.host.post_edit;
        apply_host.focus(apply_host.context);
        self.apply_handle = apply_host.apply_workspace_edit(apply_host.context, combined, token, .{
            .context = self,
            .complete = PasteOperation.onDirectApplied,
        }) catch {
            self.finish(false);
            return;
        };
    }

    fn onDirectApplied(context: *anyopaque, result: anyerror!@import("../../../browser/services/bulkEditService.zig").IBulkEditResult) void {
        const self: *PasteOperation = @ptrCast(@alignCast(context));
        if (self.done) return;
        self.apply_handle = null;
        const applied = result catch {
            self.finish(false);
            return;
        };
        self.finish(applied.is_applied);
    }

    fn onPostEditApplied(context: *anyopaque, applied: bool) void {
        const self: *PasteOperation = @ptrCast(@alignCast(context));
        if (self.done) return;
        self.edit_session = null;
        self.finish(applied);
    }

    fn resolveFunction(self: *PasteOperation) post_edit.ResolveFn(PasteEditWithProvider) {
        return .{ .context = self.controller, .resolve = ControllerSession.resolvePasteEdit };
    }

    fn disposeStateWatch(self: *PasteOperation) void {
        if (self.state_watch) |watch| watch.dispose();
        self.state_watch = null;
    }

    fn applyDefaultPasteHandler(self: *PasteOperation) void {
        const text_item = self.data_transfer.get(mime.Mimes.text) orelse self.data_transfer.get("text");
        const text = if (text_item) |item| item.asString(self.allocator) catch "" else "";
        const payload_metadata = if (self.metadata) |metadata| metadata.default_paste_payload else PastePayloadMetadata{};
        const payload = PastePayload{
            .text = text,
            .paste_on_new_line = payload_metadata.paste_on_new_line,
            .multicursor_text = payload_metadata.multicursor_text,
            .is_block = payload_metadata.is_block,
            .mode = payload_metadata.mode,
        };
        self.disposeStateWatch();
        self.controller.host.trigger_paste(self.controller.host.context, payload) catch {
            self.finish(false);
            return;
        };
        self.finish(true);
    }
};

const ControllerSession = struct {
    allocator: Allocator,
    io: std.Io,
    host: PasteEditorHost,
    shared: *CopyPasteControllerShared,
    language_features: *features.ILanguageFeaturesService,
    post_manager: *PastePostManager,
    current_paste: ?*PasteOperation = null,
    last_finished: ?bool = null,
    paste_as_action_context: ?PastePreference = null,
    resolve_adapters: std.AutoHashMap(*PasteResolveAdapter, void),
    retired_operations: std.array_list.Managed(*PasteOperation),
    retired_requests: std.array_list.Managed(*PasteEditsRequest),

    const PasteResolveAdapter = struct {
        controller: *ControllerSession,
        provider: languages.DocumentPasteEditProvider,
        callback: post_edit.ResolveCallback(PasteEditWithProvider),

        fn complete(context: *anyopaque, result: anyerror!languages.DocumentPasteEdit) void {
            const self: *PasteResolveAdapter = @ptrCast(@alignCast(context));
            const controller = self.controller;
            _ = controller.resolve_adapters.remove(self);
            defer controller.allocator.destroy(self);
            if (result) |edit| {
                self.callback.complete(self.callback.context, PasteEditWithProvider{ .edit = edit, .provider = self.provider });
            } else |err| {
                self.callback.complete(self.callback.context, err);
            }
        }
    };

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        host: PasteEditorHost,
        shared: *CopyPasteControllerShared,
        language_features: *features.ILanguageFeaturesService,
    ) !ControllerSession {
        const post_manager = try allocator.create(PastePostManager);
        errdefer allocator.destroy(post_manager);
        post_manager.* = PastePostManager.init(allocator, "pasteIntoEditor", host.post_edit, .{
            .id = changePasteTypeCommandId,
            .label = "Show paste options...",
        });
        errdefer post_manager.deinit();
        try post_manager.watchModel();
        return .{
            .allocator = allocator,
            .io = io,
            .host = host,
            .shared = shared,
            .language_features = language_features,
            .post_manager = post_manager,
            .resolve_adapters = std.AutoHashMap(*PasteResolveAdapter, void).init(allocator),
            .retired_operations = std.array_list.Managed(*PasteOperation).init(allocator),
            .retired_requests = std.array_list.Managed(*PasteEditsRequest).init(allocator),
        };
    }

    pub fn deinit(self: *ControllerSession) void {
        if (self.current_paste) |operation| {
            self.current_paste = null;
            operation.destroy();
        }
        self.post_manager.deinit();
        self.allocator.destroy(self.post_manager);
        var iterator = self.resolve_adapters.keyIterator();
        while (iterator.next()) |adapter| self.allocator.destroy(adapter.*);
        self.resolve_adapters.deinit();
        for (self.retired_requests.items) |request| request.finalize();
        self.retired_requests.deinit();
        for (self.retired_operations.items) |operation| operation.finalize();
        self.retired_operations.deinit();
    }

    pub fn finishedPaste(self: *ControllerSession) ?bool {
        if (self.current_paste != null) return null;
        return self.last_finished orelse true;
    }

    pub fn changePasteType(self: *ControllerSession) void {
        self.post_manager.tryShowSelector();
    }

    pub fn clearWidgets(self: *ControllerSession) void {
        self.post_manager.clear();
    }

    pub fn selectPasteEdit(self: *ControllerSession, index: usize) void {
        self.post_manager.selectEdit(index);
    }

    pub fn pasteAs(self: *ControllerSession, preferred: ?PastePreference) !void {
        self.host.focus(self.host.context);
        self.paste_as_action_context = preferred;
        defer self.paste_as_action_context = null;
        try self.host.execute_command(self.host.context, "editor.action.clipboardPasteAction");
    }

    pub fn handleCopy(self: *ControllerSession, event: ClipboardCopyEvent) void {
        if (!self.host.has_text_focus(self.host.context)) return;
        self.host.clear_clipboard_internal_state(self.host.context);
        if (!self.host.is_paste_as_enabled(self.host.context)) return;
        const model = self.host.get_model(self.host.context) orelse return;
        const selections = self.host.get_selections(self.host.context, self.allocator) catch return;
        defer self.allocator.free(selections);

        const default_payload = PastePayloadMetadata{
            .multicursor_text = event.multicursor_text,
            .paste_on_new_line = event.is_from_empty_selection,
            .is_block = event.is_block,
            .mode = null,
        };

        var providers = std.array_list.Managed(languages.DocumentPasteEditProvider).init(self.allocator);
        defer providers.deinit();
        const ordered = self.language_features.document_paste_edit_provider.ordered(self.allocator, model, false) catch return;
        defer self.allocator.free(ordered);
        for (ordered) |provider| {
            if (provider.prepare_document_paste != null) providers.append(provider) catch return;
        }
        if (providers.items.len == 0) {
            self.setCopyMetadata(default_payload, null, &.{});
            return;
        }

        const handle = generateUuid(self.io, self.allocator) catch return;
        defer self.allocator.free(handle);
        var copy_mime_types: std.ArrayList([]const u8) = .empty;
        defer copy_mime_types.deinit(self.allocator);
        for (providers.items) |provider| {
            for (provider.copy_mime_types) |copy_mime| copy_mime_types.append(self.allocator, copy_mime) catch {};
        }
        self.setCopyMetadata(default_payload, handle, copy_mime_types.items);

        self.shared.clearCurrentCopy();
        const operations = self.allocator.alloc(*CopyOperation, providers.items.len) catch return;
        const ranges = self.allocator.dupe(Range, event.source_ranges) catch {
            self.allocator.free(operations);
            return;
        };
        var created: usize = 0;
        for (providers.items, operations) |provider, *slot| {
            slot.* = CopyOperation.create(self.allocator, provider.copy_mime_types) catch {
                for (operations[0..created]) |operation| {
                    var owned = operation;
                    owned.destroy();
                }
                self.allocator.free(operations);
                self.allocator.free(ranges);
                return;
            };
            created += 1;
        }
        const owned_handle = self.allocator.dupe(u8, handle) catch {
            for (operations) |operation| {
                var owned = operation;
                owned.destroy();
            }
            self.allocator.free(operations);
            self.allocator.free(ranges);
            return;
        };
        self.shared.current_copy_operation = .{
            .handle = owned_handle,
            .operations = operations,
            .ranges = ranges,
            .base_transfer = data_transfer.VSDataTransfer.init(self.allocator),
        };
        const current = &self.shared.current_copy_operation.?;
        for (providers.items, operations) |provider, copy_operation| {
            if (provider.prepare_document_paste) |prepare| {
                const pending = prepare(
                    provider.context,
                    self.allocator,
                    model.interface(),
                    current.ranges,
                    &current.base_transfer,
                    CancellationToken.None,
                    .{ .context = copy_operation, .complete = CopyOperationComplete.complete },
                ) catch blk: {
                    CopyOperationComplete.complete(copy_operation, null);
                    break :blk null;
                };
                if (!copy_operation.done and !copy_operation.canceled) {
                    copy_operation.pending = pending;
                } else if (pending) |value| {
                    value.dispose();
                }
            } else {
                CopyOperationComplete.complete(copy_operation, null);
            }
        }
    }

    const CopyOperationComplete = struct {
        fn complete(context: *anyopaque, result: anyerror!?data_transfer.VSDataTransfer) void {
            const operation: *CopyOperation = @ptrCast(@alignCast(context));
            operation.complete(result);
        }
    };

    fn setCopyMetadata(self: *ControllerSession, payload: PastePayloadMetadata, id: ?[]const u8, copy_mime_types: []const []const u8) void {
        const json = CopyMetadataJson{
            .id = id,
            .providerCopyMimeTypes = copy_mime_types,
            .defaultPastePayload = .{
                .multicursorText = payload.multicursor_text,
                .pasteOnNewLine = payload.paste_on_new_line,
                .isBlock = payload.is_block,
                .mode = payload.mode,
            },
        };
        const serialized = std.json.Stringify.valueAlloc(self.allocator, json, .{}) catch return;
        defer self.allocator.free(serialized);
        self.host.write_clipboard_metadata(self.host.context, vscodeClipboardMime, serialized) catch {};
    }

    fn fetchCopyMetadata(self: *ControllerSession, raw: ?[]const u8, event_metadata: ?ClipboardPasteMetadata, arena: Allocator) ?CopyMetadata {
        _ = self;
        if (raw) |text| {
            const json = std.json.parseFromSliceLeaky(CopyMetadataJson, arena, text, .{}) catch return null;
            return .{
                .id = json.id,
                .provider_copy_mime_types = json.providerCopyMimeTypes,
                .default_paste_payload = if (json.defaultPastePayload) |payload| .{
                    .multicursor_text = payload.multicursorText,
                    .paste_on_new_line = payload.pasteOnNewLine,
                    .is_block = payload.isBlock,
                    .mode = payload.mode,
                } else .{},
            };
        }
        if (event_metadata) |metadata| {
            return .{
                .default_paste_payload = .{
                    .multicursor_text = metadata.multicursor_text,
                    .paste_on_new_line = metadata.is_from_empty_selection,
                    .is_block = metadata.is_block,
                    .mode = metadata.mode,
                },
            };
        }
        return null;
    }

    pub fn handlePaste(self: *ControllerSession, event: *ClipboardPasteEvent) void {
        if (!self.host.has_text_focus(self.host.context)) return;
        if (self.current_paste) |operation| {
            self.current_paste = null;
            operation.cancel();
        }
        const model = self.host.get_model(self.host.context) orelse return;
        const selections = self.host.get_selections(self.host.context, self.allocator) catch return;
        defer self.allocator.free(selections);
        if (selections.len == 0) return;
        if (self.host.is_read_only(self.host.context) or
            (!self.host.is_paste_as_enabled(self.host.context) and self.paste_as_action_context == null))
        {
            return;
        }

        const metadata_raw = blk: {
            const item = event.data_transfer.get(vscodeClipboardMime) orelse break :blk null;
            break :blk item.asString(self.allocator) catch null;
        };
        var transfer = event.data_transfer.clone(self.allocator) catch return;
        transfer.delete(vscodeClipboardMime);
        defer transfer.deinit();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const metadata = self.fetchCopyMetadata(metadata_raw, event.metadata, arena.allocator());
        const preferred = self.paste_as_action_context;

        var potential: std.ArrayList([]const u8) = .empty;
        var iterator = transfer.entries();
        while (iterator.next()) |entry| potential.append(arena.allocator(), entry.mime) catch {};
        if (metadata) |value| {
            if (value.provider_copy_mime_types) |types| {
                for (types) |mime_type| potential.append(arena.allocator(), mime_type) catch {};
            }
        }
        potential.append(arena.allocator(), mime.Mimes.uriList) catch {};

        var all_providers = std.array_list.Managed(languages.DocumentPasteEditProvider).init(arena.allocator());
        const ordered = self.language_features.document_paste_edit_provider.ordered(self.allocator, model, false) catch return;
        defer self.allocator.free(ordered);
        for (ordered) |provider| {
            if (preferred) |preference| {
                if (!self.providerMatchesPreference(provider, preference)) continue;
            }
            var matches = false;
            for (provider.paste_mime_types) |pattern| {
                if (data_transfer.matchesMimeType(self.allocator, pattern, potential.items)) {
                    matches = true;
                    break;
                }
            }
            if (matches) all_providers.append(provider) catch {};
        }
        if (all_providers.items.len == 0) {
            if (preferred) |preference| {
                self.showPasteAsNoEditMessage(selections, preference);
                event.setHandled();
            }
            return;
        }

        event.setHandled();
        if (self.paste_as_action_context != null) {
            self.showPasteAsPick(preferred, all_providers.items, selections, &transfer, metadata);
        } else {
            self.doPasteInline(all_providers.items, selections, &transfer, metadata);
        }
    }

    pub fn doPasteInline(
        self: *ControllerSession,
        providers: []const languages.DocumentPasteEditProvider,
        selections: []const Selection,
        transfer: *const data_transfer.VSDataTransfer,
        metadata: ?CopyMetadata,
    ) void {
        const model = self.host.get_model(self.host.context) orelse return;
        const operation = PasteOperation.create(self, model, selections, transfer) catch return;
        operation.setMetadata(metadata) catch {
            operation.destroy();
            return;
        };
        self.current_paste = operation;
        self.last_finished = null;
        operation.startInline(providers);
    }

    pub fn showPasteAsPick(
        self: *ControllerSession,
        preferred: ?PastePreference,
        providers: []const languages.DocumentPasteEditProvider,
        selections: []const Selection,
        transfer: *const data_transfer.VSDataTransfer,
        metadata: ?CopyMetadata,
    ) void {
        const model = self.host.get_model(self.host.context) orelse return;
        const operation = PasteOperation.create(self, model, selections, transfer) catch return;
        operation.setMetadata(metadata) catch {
            operation.destroy();
            return;
        };
        operation.setPreferred(preferred) catch {
            operation.destroy();
            return;
        };
        self.current_paste = operation;
        self.last_finished = null;
        operation.startPick(providers, preferred);
    }

    fn showPasteAsNoEditMessage(self: *ControllerSession, selections: []const Selection, preference: PastePreference) void {
        const label = switch (preference) {
            .only => |kind| kind.value,
            .preferences => |preferences| blk: {
                if (preferences.len == 0) break :blk "empty";
                var buffer: std.ArrayList(u8) = .empty;
                defer buffer.deinit(self.allocator);
                for (preferences, 0..) |kind, index| {
                    if (index > 0) buffer.appendSlice(self.allocator, ", ") catch {};
                    buffer.appendSlice(self.allocator, kind.value) catch {};
                }
                break :blk buffer.items;
            },
            .provider_id => |id| id,
        };
        const message = std.fmt.allocPrint(self.allocator, "No paste edits for '{s}' found", .{label}) catch return;
        defer self.allocator.free(message);
        if (selections.len > 0) self.host.post_edit.notification.err(self.host.post_edit.notification.context, message);
    }

    pub fn providerMatchesPreference(self: *ControllerSession, provider: languages.DocumentPasteEditProvider, preference: PastePreference) bool {
        _ = self;
        switch (preference) {
            .only => |kind| {
                for (provider.provided_paste_edit_kinds) |provided| {
                    if (kind.contains(provided)) return true;
                }
            },
            .preferences => |preferences| {
                for (provider.provided_paste_edit_kinds) |provided| {
                    for (preferences) |preferred| {
                        if (preferred.contains(provided)) return true;
                    }
                }
            },
            .provider_id => |id| return provider.id != null and std.mem.eql(u8, provider.id.?, id),
        }
        return false;
    }

    fn isDefaultTextProvider(self: *ControllerSession, provider: languages.DocumentPasteEditProvider) bool {
        _ = self;
        return provider.id != null and std.mem.eql(u8, provider.id.?, "text");
    }

    pub fn getInitialActiveEditIndex(self: *ControllerSession, model: *TextModel, edits: []const PasteEditWithProvider) usize {
        const preferred = self.host.get_paste_as_preferences(self.host.context, model);
        for (preferred) |configuration| {
            const desired_kind = HierarchicalKind.init(configuration);
            for (edits, 0..) |edit, index| {
                if (desired_kind.contains(edit.edit.kind)) return index;
            }
        }
        return 0;
    }

    fn resolvePasteEdit(context: *anyopaque, edit: PasteEditWithProvider, token: CancellationToken, callback: post_edit.ResolveCallback(PasteEditWithProvider)) anyerror!?IDisposable {
        const controller: *ControllerSession = @ptrCast(@alignCast(context));
        if (edit.provider.resolve_document_paste_edit) |resolve| {
            const adapter = try controller.allocator.create(PasteResolveAdapter);
            errdefer controller.allocator.destroy(adapter);
            adapter.* = .{ .controller = controller, .provider = edit.provider, .callback = callback };
            try controller.resolve_adapters.put(adapter, {});
            return resolve(edit.provider.context, controller.allocator, edit.edit, token, .{
                .context = adapter,
                .complete = PasteResolveAdapter.complete,
            }) catch |err| {
                _ = controller.resolve_adapters.remove(adapter);
                controller.allocator.destroy(adapter);
                return err;
            };
        }
        callback.complete(callback.context, edit);
        return null;
    }
};

fn generateUuid(io: std.Io, allocator: Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    // RFC 4122 version 4 variant, matching crypto.randomUUID upstream.
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = "0123456789abcdef";
    const result = try allocator.alloc(u8, 36);
    var out: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (index == 4 or index == 6 or index == 8 or index == 10) {
            result[out] = '-';
            out += 1;
        }
        result[out] = hex[byte >> 4];
        result[out + 1] = hex[byte & 0x0f];
        out += 2;
    }
    return result;
}

test "generateUuid: version 4 shape" {
    const value = try generateUuid(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(value);
    try std.testing.expectEqual(@as(usize, 36), value.len);
    try std.testing.expectEqual(@as(u8, '4'), value[14]);
    try std.testing.expectEqual(@as(u8, '-'), value[8]);
}

// Native clipboard and picker services can detach independently of the
// editor. End their requests on detach, keeping the contribution alive.
pub const CopyPasteController = struct {
    pub const ID = "editor.contrib.copyPasteActionController";
    const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
    pub const Session = ControllerSession;
    editor: *Editor,
    session: ?Session = null,
    services: usize = 0,
    will_change_model: usize = 0,
    did_change_model: usize = 0,
    on_will_paste: usize = 0,
    on_will_copy: usize = 0,
    on_will_cut: usize = 0,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        self.on_will_paste = try editor.on_will_paste.listen(self, paste);
        errdefer editor.on_will_paste.unlisten(self.on_will_paste);
        self.on_will_copy = try editor.on_will_copy.listen(self, copy);
        errdefer editor.on_will_copy.unlisten(self.on_will_copy);
        self.on_will_cut = try editor.on_will_cut.listen(self, copy);
        errdefer editor.on_will_cut.unlisten(self.on_will_cut);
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
        self.session = try Session.init(self.editor.allocator, binding.host.services.io, binding.pasteEditorHost(), &binding.host.shared, &binding.host.services.language_features);
    }

    fn paste(e: *ClipboardPasteEvent, self: *@This()) !void {
        if (self.session) |*s| s.handlePaste(e);
    }

    fn copy(e: ClipboardCopyEvent, self: *@This()) !void {
        if (self.session) |*s| s.handleCopy(e);
    }

    pub fn dispose(self: *@This()) void {
        self.editor.on_will_change_model.unlisten(self.will_change_model);
        self.editor.on_did_change_model.unlisten(self.did_change_model);
        self.editor.on_did_change_paste_drop_boundary.unlisten(self.services);
        self.editor.on_will_paste.unlisten(self.on_will_paste);
        self.editor.on_will_copy.unlisten(self.on_will_copy);
        self.editor.on_will_cut.unlisten(self.on_will_cut);
        self.detach();
        self.editor.allocator.destroy(self);
    }
};
