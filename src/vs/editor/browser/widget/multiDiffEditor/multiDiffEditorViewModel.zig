// Port of `src/vs/editor/browser/widget/multiDiffEditor/multiDiffEditorViewModel.ts`.
// Native worker events and a window deadline replace ObservablePromise.
// Model references survive template eviction; independently mounted editors
// borrow the item view model and the two real resource documents.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const model = @import("model.zig");
const diff = @import("../diffEditor/diffEditorViewModel.zig");
const Options = @import("../diffEditor/diffEditorOptions.zig").Options;
const EditorDocument = @import("../codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const Selection = @import("../../../common/core/selection.zig").Selection;
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const runOnChangeModule = @import("../../../../base/common/observableInternal/utils/runOnChange.zig");
const observableSignalModule = @import("../../../../base/common/observableInternal/observables/observableSignal.zig");
const observableModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");
const time = @import("../../../../base/common/timeCompat.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const Worker = @import("../../services/editorWorkerService.zig").EditorWorkerService;
const Cache = @import("../diffEditor/diffProviderFactoryService.zig").Cache;

pub const WorkerServices = struct { worker: *Worker, cache: ?*Cache = null };

pub const DocumentDiffItemViewModel = struct {
    allocator: Allocator,
    owner: *MultiDiffEditorViewModel,
    documentDiffItem: *model.IDocumentDiffItem,
    refs: usize = 1,
    original: *EditorDocument,
    modified: *EditorDocument,
    diffEditorViewModel: diff.DiffEditorViewModel,
    options: Options,
    key: []u8,
    identity: usize,
    collapsed_observable: *observableModule.ObservableValue(bool, void),
    last_template_data_observable: *observableModule.ObservableValue(LastTemplateData, void),
    is_focused_observable: *observableModule.ObservableValue(bool, void),
    isReady: bool = false,
    change: *observableSignalModule.ObservableSignal(void),
    on_did_change_options: *observableSignalModule.ObservableSignal(void),
    diff_listener: ?*runOnChangeModule.RunOnChange(void, void) = null,
    options_listener: ?usize = null,
    ready_task: dispatch.Task = .{},
    notify_task: dispatch.Task = .{},
    pub const LastTemplateData = struct {
        // The upstream starts with a 500-pixel estimate; a terminal row is
        // the line-height unit, so the initial estimate is 25 rows.
        expandedContentHeight: usize = 25,
        selections: ?[]Selection = null,
    };

    fn effectiveOptions(options: Options) Options {
        var result = options.normalize();
        result.hide_unchanged_regions = true;
        return result;
    }
    fn computationOptions(options: Options) diff.Options {
        return .{
            .ignore_trim_whitespace = options.ignore_trim_whitespace,
            .max_computation_time_ms = options.max_computation_time_ms,
            .diff_algorithm = options.diff_algorithm,
            .show_moves = options.show_moves,
        };
    }
    fn regionOptions(options: Options) diff.UnchangedRegionOptions {
        return .{ .enabled = options.hide_unchanged_regions, .minimum = options.hide_unchanged_regions_minimum_line_count, .context = options.hide_unchanged_regions_context_line_count };
    }
    fn getDocument(owner: *MultiDiffEditorViewModel, source: ?model.DiffItemSource, key: []const u8, side: []const u8) !*EditorDocument {
        if (source) |item| if (item.textModel) |document| {
            document.retain();
            return document;
        };
        // An absent side has no real URI; a distinct synthetic model is
        // retained for this item's lifetime, even while the view is unbound.
        const path = try std.fmt.allocPrint(owner.allocator, "/multiDiff/{s}/{s}", .{ side, key });
        defer owner.allocator.free(path);
        return EditorDocument.createFromText(owner.allocator, owner.io, "", "", .{ .scheme = "inmemory", .path = .{ .raw = path } });
    }
    fn makeKey(allocator: Allocator, item: *model.IDocumentDiffItem) ![]u8 {
        const a = if (item.original) |source| try std_uri.resourceKey(allocator, source.uri) else null;
        defer if (a) |value| allocator.free(value);
        const b = if (item.modified) |source| try std_uri.resourceKey(allocator, source.uri) else null;
        defer if (b) |value| allocator.free(value);
        return std.json.Stringify.valueAlloc(allocator, [2]?[]const u8{ a, b }, .{});
    }
    fn create(owner: *MultiDiffEditorViewModel, document: *model.IDocumentDiffItem) !*DocumentDiffItemViewModel {
        const allocator = owner.allocator;
        const self = try allocator.create(DocumentDiffItemViewModel);
        errdefer allocator.destroy(self);
        const key = try makeKey(allocator, document);
        errdefer allocator.free(key);
        const original = try getDocument(owner, document.original, key, "original");
        errdefer original.release();
        const modified = try getDocument(owner, document.modified, key, "modified");
        errdefer modified.release();
        const options = effectiveOptions(document.options);
        const options_changed = try observableSignalModule.observableSignal(void, allocator, "DocumentDiffItemViewModel.optionsChanged", null);
        errdefer options_changed.destroy();
        const change = try observableSignalModule.observableSignal(void, allocator, "DocumentDiffItemViewModel.changed", null);
        errdefer change.destroy();
        const collapsed_value = try observableModule.observableValue(bool, void, allocator, "DocumentDiffItemViewModel.collapsed", false, null);
        errdefer collapsed_value.destroy();
        const focused = try observableModule.observableValue(bool, void, allocator, "DocumentDiffItemViewModel.isFocused", false, null);
        errdefer focused.destroy();
        const template_data = try observableModule.observableValue(LastTemplateData, void, allocator, "DocumentDiffItemViewModel.lastTemplateData", .{}, null);
        errdefer template_data.destroy();
        self.* = .{
            .allocator = allocator,
            .owner = owner,
            .documentDiffItem = document.retain(),
            .original = original,
            .modified = modified,
            .diffEditorViewModel = try diff.DiffEditorViewModel.init(allocator, original.model, modified.model, computationOptions(options)),
            .options = options,
            .collapsed_observable = collapsed_value,
            .is_focused_observable = focused,
            .key = key,
            .identity = @intFromPtr(self),
            .last_template_data_observable = template_data,
            .change = change,
            .on_did_change_options = options_changed,
            .ready_task = .{ .context = self, .queue = owner.queue, .run = onReadyDeadline },
            .notify_task = .{ .context = self, .queue = owner.queue, .run = onNotifyDeadline },
        };
        errdefer {
            self.ready_task.schedule(null);
            self.notify_task.schedule(null);
            self.diffEditorViewModel.deinit();
            self.documentDiffItem.release();
            self.change.destroy();
            self.on_did_change_options.destroy();
            self.collapsed_observable.destroy();
            self.is_focused_observable.destroy();
            self.last_template_data_observable.destroy();
        }
        try self.diffEditorViewModel.setPersistentUnchangedRegionOptions(regionOptions(options));
        try self.diffEditorViewModel.startListening();
        if (owner.worker) |services| {
            try self.diffEditorViewModel.initializeEmptyState();
            self.diffEditorViewModel.attachWorker(services.worker, services.cache, owner.queue);
            self.ready_task.schedule(time.milliTimestamp(owner.queue.io) +| 1000);
        } else {
            try self.diffEditorViewModel.compute();
            self.isReady = true;
        }
        self.diff_listener = try runOnChangeModule.runOnChange(void, void, allocator, self.diffEditorViewModel.diffChangedObservable(), self, onDiffChangedSignal);
        errdefer self.diff_listener.?.destroy();
        self.options_listener = try document.onOptionsDidChange.listen(self, onOptionsChanged);
        return self;
    }
    fn retain(self: *DocumentDiffItemViewModel) *DocumentDiffItemViewModel {
        self.refs += 1;
        return self;
    }
    fn release(self: *DocumentDiffItemViewModel) void {
        std.debug.assert(self.refs != 0);
        self.refs -= 1;
        if (self.refs != 0) return;
        self.ready_task.schedule(null);
        self.notify_task.schedule(null);
        if (self.diff_listener) |listener| listener.destroy();
        if (self.options_listener) |listener| self.documentDiffItem.onOptionsDidChange.unlisten(listener);
        self.diffEditorViewModel.deinit();
        self.change.destroy();
        self.on_did_change_options.destroy();
        if (self.lastTemplateData().selections) |selections| self.allocator.free(selections);
        self.collapsed_observable.destroy();
        self.is_focused_observable.destroy();
        self.last_template_data_observable.destroy();
        self.original.release();
        self.modified.release();
        self.documentDiffItem.release();
        self.allocator.free(self.key);
        self.allocator.destroy(self);
    }
    pub fn getKey(self: *const DocumentDiffItemViewModel) []const u8 {
        return self.key;
    }
    pub fn isBinary(self: *const DocumentDiffItemViewModel) bool {
        return (self.documentDiffItem.original != null and self.documentDiffItem.original.?.textModel == null) or (self.documentDiffItem.modified != null and self.documentDiffItem.modified.?.textModel == null);
    }
    pub fn isActive(self: *const DocumentDiffItemViewModel) bool {
        return self.owner.activeDiffItem() == self;
    }
    pub fn isFirst(self: *const DocumentDiffItemViewModel) bool {
        return self.owner.items().len > 0 and self.owner.items()[0] == self;
    }
    pub fn setActive(self: *DocumentDiffItemViewModel) !void {
        try self.owner.setActive(self);
    }
    pub fn collapsed(self: *const DocumentDiffItemViewModel) bool {
        return self.collapsed_observable.get();
    }

    pub fn isFocused(self: *const DocumentDiffItemViewModel) bool {
        return self.is_focused_observable.get();
    }

    pub fn collapsedObservable(self: *DocumentDiffItemViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.collapsed_observable.observable();
    }

    pub fn focusedObservable(self: *DocumentDiffItemViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.is_focused_observable.observable();
    }

    pub fn setFocused(self: *DocumentDiffItemViewModel, focused: bool) !void {
        if (self.isFocused() == focused) return;
        self.is_focused_observable.set(focused, null, null);
        if (focused) {
            if (self.owner.focusedDiffItem()) |old| old.is_focused_observable.set(false, null, null);
            self.owner.focused_diff_item_observable.set(self, null, null);
            try self.owner.setActive(self);
        } else if (self.owner.focusedDiffItem() == self) {
            self.owner.focused_diff_item_observable.set(null, null, null);
            // Upstream's writable-cache derived active item retains the last
            // focused item on blur. Only a change of active item invalidates
            // its observers.
        }
    }
    pub fn setCollapsed(self: *DocumentDiffItemViewModel, next_collapsed: bool) !void {
        if (self.collapsed() == next_collapsed) return;
        self.collapsed_observable.set(next_collapsed, null, null);
        self.change.trigger(null, null);
    }
    pub fn lastTemplateData(self: *const DocumentDiffItemViewModel) LastTemplateData {
        return self.last_template_data_observable.get();
    }

    pub fn lastTemplateDataObservable(self: *DocumentDiffItemViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(LastTemplateData) {
        return self.last_template_data_observable.observable();
    }

    pub fn setLastTemplateData(self: *DocumentDiffItemViewModel, expanded_height: usize, selections: ?[]const Selection) !void {
        const owned = if (selections) |values| try self.allocator.dupe(Selection, values) else null;
        if (self.lastTemplateData().selections) |old| self.allocator.free(old);
        self.last_template_data_observable.set(.{ .expandedContentHeight = expanded_height, .selections = owned }, null, null);
    }
    fn onDiffChangedSignal(self: *DocumentDiffItemViewModel, _: void, _: void, _: []const void) !void {
        try onDiffChanged({}, self);
    }

    fn onDiffChanged(_: void, self: *DocumentDiffItemViewModel) !void {
        // Complete on the window dispatcher, after the model emitter returns.
        // Publishing now could mount a new view and subscribe to that emitter
        // while it is delivering the worker completion.
        if (!self.isReady) self.ready_task.schedule(time.milliTimestamp(self.ready_task.queue.?.io));
        self.notify_task.post();
    }
    fn onReadyDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *DocumentDiffItemViewModel = @ptrCast(@alignCast(context));
        self.isReady = true;
        self.owner.publishReady() catch |err| {
            self.owner.last_error = err;
        };
        return true;
    }
    fn onNotifyDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *DocumentDiffItemViewModel = @ptrCast(@alignCast(context));
        self.change.trigger(null, null);
        return true;
    }
    fn onOptionsChanged(_: void, self: *DocumentDiffItemViewModel) !void {
        const options = effectiveOptions(self.documentDiffItem.options);
        if (std.meta.eql(self.options, options)) {
            self.on_did_change_options.trigger(null, null);
            return;
        }
        self.options = options;
        const next = computationOptions(options);
        const changed = !std.meta.eql(next, self.diffEditorViewModel.options());
        if (self.diffEditorViewModel.mounted_view_count == 0) {
            self.diffEditorViewModel.setOptions(next);
            if (changed) self.diffEditorViewModel.requestRecompute(0);
        }
        try self.diffEditorViewModel.setPersistentUnchangedRegionOptions(regionOptions(options));
        self.on_did_change_options.trigger(null, null);
    }
};

const ItemsRetirement = struct {
    allocator: Allocator,
    retired: ?[]*DocumentDiffItemViewModel = null,

    fn retire(context: ?*anyopaque, allocator: Allocator, value: []*DocumentDiffItemViewModel) void {
        const self: *ItemsRetirement = @ptrCast(@alignCast(context.?));
        if (self.retired) |items| {
            for (items) |item| item.release();
            if (items.len > 0) allocator.free(items);
        }
        self.retired = value;
    }

    fn deinit(self: *ItemsRetirement) void {
        if (self.retired) |items| {
            for (items) |item| item.release();
            if (items.len > 0) self.allocator.free(items);
        }
        self.retired = null;
    }
};

pub const MultiDiffEditorViewModel = struct {
    allocator: Allocator,
    io: Io,
    model: model.IMultiDiffEditorModel,
    queue: *dispatch.Queue,
    worker: ?WorkerServices,
    pending: []*DocumentDiffItemViewModel = &.{},
    items_observable: *observableModule.ObservableValue([]*DocumentDiffItemViewModel, void),
    items_retirement: *ItemsRetirement,
    is_loading_observable: *observableModule.ObservableValue(bool, void),
    focused_diff_item_observable: *observableModule.ObservableValue(?*DocumentDiffItemViewModel, void),
    active_diff_item_observable: *observableModule.ObservableValue(?*DocumentDiffItemViewModel, void),
    document_listener: ?usize = null,
    last_error: ?anyerror = null,
    on_did_change_items: *observableSignalModule.ObservableSignal(void),
    on_did_change_active_item: *observableSignalModule.ObservableSignal(void),
    on_did_change_loading: *observableSignalModule.ObservableSignal(void),

    pub fn create(allocator: Allocator, io: Io, source: model.IMultiDiffEditorModel, queue: *dispatch.Queue, worker: ?WorkerServices) !*MultiDiffEditorViewModel {
        const self = try allocator.create(MultiDiffEditorViewModel);
        errdefer allocator.destroy(self);
        const items_changed = try observableSignalModule.observableSignal(void, allocator, "MultiDiffEditorViewModel.itemsChanged", null);
        errdefer items_changed.destroy();
        const active_changed = try observableSignalModule.observableSignal(void, allocator, "MultiDiffEditorViewModel.activeItemChanged", null);
        errdefer active_changed.destroy();
        const loading_changed = try observableSignalModule.observableSignal(void, allocator, "MultiDiffEditorViewModel.loadingChanged", null);
        errdefer loading_changed.destroy();
        const is_loading = try observableModule.observableValue(bool, void, allocator, "MultiDiffEditorViewModel.isLoading", true, null);
        errdefer is_loading.destroy();
        const focused_item = try observableModule.observableValue(?*DocumentDiffItemViewModel, void, allocator, "MultiDiffEditorViewModel.focusedItem", null, null);
        errdefer focused_item.destroy();
        const active_item = try observableModule.observableValue(?*DocumentDiffItemViewModel, void, allocator, "MultiDiffEditorViewModel.activeItem", null, null);
        errdefer active_item.destroy();
        const items_value = try observableModule.observableValue([]*DocumentDiffItemViewModel, void, allocator, "MultiDiffEditorViewModel.items", &.{}, null);
        errdefer items_value.destroy();
        const items_retirement = try allocator.create(ItemsRetirement);
        errdefer allocator.destroy(items_retirement);
        items_retirement.* = .{ .allocator = allocator };
        items_value.dispose_value = ItemsRetirement.retire;
        items_value.dispose_value_context = items_retirement;
        self.* = .{
            .allocator = allocator,
            .io = io,
            .model = source,
            .queue = queue,
            .worker = worker,
            .on_did_change_items = items_changed,
            .on_did_change_active_item = active_changed,
            .on_did_change_loading = loading_changed,
            .is_loading_observable = is_loading,
            .focused_diff_item_observable = focused_item,
            .active_diff_item_observable = active_item,
            .items_observable = items_value,
            .items_retirement = items_retirement,
        };
        errdefer self.destroy();
        self.document_listener = try source.on_did_change_documents.listen(self, onDocumentsChanged);
        try self.updateDocuments();
        return self;
    }
    pub fn destroy(self: *MultiDiffEditorViewModel) void {
        if (self.document_listener) |listener| self.model.on_did_change_documents.unlisten(listener);
        self.releaseItems(self.pending);
        self.on_did_change_items.destroy();
        self.on_did_change_active_item.destroy();
        self.on_did_change_loading.destroy();
        self.is_loading_observable.destroy();
        self.focused_diff_item_observable.destroy();
        self.active_diff_item_observable.destroy();
        self.items_observable.destroy();
        self.items_retirement.deinit();
        self.allocator.destroy(self.items_retirement);
        self.allocator.destroy(self);
    }
    pub fn items(self: *const MultiDiffEditorViewModel) []*DocumentDiffItemViewModel {
        return self.items_observable.get();
    }

    pub fn itemsObservable(self: *MultiDiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable([]*DocumentDiffItemViewModel) {
        return self.items_observable.observable();
    }

    pub fn isLoading(self: *const MultiDiffEditorViewModel) bool {
        return self.is_loading_observable.get();
    }

    pub fn focusedDiffItem(self: *const MultiDiffEditorViewModel) ?*DocumentDiffItemViewModel {
        return self.focused_diff_item_observable.get();
    }

    pub fn activeDiffItem(self: *const MultiDiffEditorViewModel) ?*DocumentDiffItemViewModel {
        return self.active_diff_item_observable.get();
    }

    pub fn loadingObservable(self: *MultiDiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.is_loading_observable.observable();
    }

    pub fn focusedItemObservable(self: *MultiDiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(?*DocumentDiffItemViewModel) {
        return self.focused_diff_item_observable.observable();
    }

    pub fn activeItemObservable(self: *MultiDiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(?*DocumentDiffItemViewModel) {
        return self.active_diff_item_observable.observable();
    }

    fn releaseItems(self: *MultiDiffEditorViewModel, values: []*DocumentDiffItemViewModel) void {
        for (values) |item| item.release();
        if (values.len > 0) self.allocator.free(values);
    }
    fn onDocumentsChanged(_: void, self: *MultiDiffEditorViewModel) !void {
        try self.updateDocuments();
    }
    fn updateDocuments(self: *MultiDiffEditorViewModel) !void {
        const docs = self.model.documents(self.model.context);
        const next = try self.allocator.alloc(*DocumentDiffItemViewModel, if (docs == .items) docs.items.len else 0);
        var count: usize = 0;
        var adopted = false;
        errdefer if (!adopted) {
            for (next[0..count]) |item| item.release();
            self.allocator.free(next);
        };
        var cache: std.AutoHashMap(*model.IDocumentDiffItem, *DocumentDiffItemViewModel) = .init(self.allocator);
        defer cache.deinit();
        for (self.items()) |item| try cache.put(item.documentDiffItem, item);
        for (self.pending) |item| try cache.put(item.documentDiffItem, item);
        if (docs == .items) for (docs.items, 0..) |document, i| {
            const existing = cache.get(document);
            next[i] = if (existing) |item| item.retain() else try DocumentDiffItemViewModel.create(self, document);
            count += 1;
        };
        self.releaseItems(self.pending);
        self.pending = next;
        adopted = true;
        try self.setLoading(docs == .loading or for (next) |item| {
            if (!item.isReady) break true;
        } else false);
        try self.publishReady();
    }
    fn setLoading(self: *MultiDiffEditorViewModel, value: bool) !void {
        if (self.isLoading() == value) return;
        self.is_loading_observable.set(value, null, null);
        self.on_did_change_loading.trigger(null, null);
    }
    fn publishReady(self: *MultiDiffEditorViewModel) !void {
        for (self.pending) |item| if (!item.isReady) return;
        if (!std.mem.eql(*DocumentDiffItemViewModel, self.pending, self.items())) {
            const result = try self.allocator.alloc(*DocumentDiffItemViewModel, self.pending.len);
            for (result, self.pending) |*dst, src| dst.* = src.retain();
            const previous = self.items();
            _ = previous;
            self.items_observable.set(result, null, null);
            const focused = self.focusedDiffItem();
            const active = self.activeDiffItem();
            const active_removed = active != null and std.mem.indexOfScalar(*DocumentDiffItemViewModel, result, active.?) == null;
            if (focused) |item| if (std.mem.indexOfScalar(*DocumentDiffItemViewModel, result, item) == null) {
                item.is_focused_observable.set(false, null, null);
                self.focused_diff_item_observable.set(null, null, null);
            };
            if (active_removed) self.active_diff_item_observable.set(null, null, null);
            // Consumers release bindings while the previous items are alive.
            self.on_did_change_items.trigger(null, null);
            if (active_removed) self.on_did_change_active_item.trigger(null, null);
        }
        self.releaseRetiredItems();
        try self.setLoading(self.model.documents(self.model.context) == .loading);
    }
    fn releaseRetiredItems(self: *MultiDiffEditorViewModel) void {
        self.items_retirement.deinit();
    }

    pub fn setActive(self: *MultiDiffEditorViewModel, item: ?*DocumentDiffItemViewModel) !void {
        if (item) |value| if (std.mem.indexOfScalar(*DocumentDiffItemViewModel, self.items(), value) == null) return error.UnknownDiffItem;
        if (self.activeDiffItem() == item) return;
        self.active_diff_item_observable.set(item, null, null);
        self.on_did_change_active_item.trigger(null, null);
    }
    pub fn collapseAll(self: *MultiDiffEditorViewModel) !void {
        for (self.items()) |item| try item.setCollapsed(true);
    }
    pub fn expandAll(self: *MultiDiffEditorViewModel) !void {
        for (self.items()) |item| try item.setCollapsed(false);
    }
};
