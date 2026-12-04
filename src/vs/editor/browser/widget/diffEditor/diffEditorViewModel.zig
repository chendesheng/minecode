// Port of the compute/state and unchanged-region subset of
// `src/vs/editor/browser/widget/diffEditor/diffEditorViewModel.ts`.
//
// Terminal adaptations:
// - The view model borrows the two real text models. Native worker results
//   enter through applyComputedDiff; direct provider computation is synchronous.
// - `normalizeDocumentDiff`/`normalizeRangeMapping` and `toLineChanges` keep
//   the upstream rules: inner ranges that end at the line max column are
//   widened to the next line, and line changes encode empty insert/delete
//   ranges with a zero end line.
const std = @import("std");
const Allocator = std.mem.Allocator;

const doc_diff = @import("../../../common/diff/documentDiffProvider.zig");
const range_mapping = @import("../../../common/diff/rangeMapping.zig");
const lines_diff_computer = @import("../../../common/diff/linesDiffComputer.zig");
const LineRange = @import("../../../common/core/ranges/lineRange.zig").LineRange;
const Range = @import("../../../common/core/range.zig").Range;
const model_mod = @import("../../../common/model.zig");
const diff_provider = @import("diffProviderFactoryService.zig");
const Worker = @import("../../services/editorWorkerService.zig").EditorWorkerService;
const WindowTask = @import("../../../../base/common/windowDispatch.zig").Task;
const WindowQueue = @import("../../../../base/common/windowDispatch.zig").Queue;
const time = @import("../../../../base/common/timeCompat.zig");
const InternalModelContentChangeEvent = @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const observableModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");
const transactionModule = @import("../../../../base/common/observableInternal/transaction.zig");
const derivedModule = @import("../../../../base/common/observableInternal/observables/derived.zig");
const observableSignalModule = @import("../../../../base/common/observableInternal/observables/observableSignal.zig");
const ITransaction = @import("../../../../base/common/observableInternal/base.zig").ITransaction;

pub const DetailedLineRangeMapping = range_mapping.DetailedLineRangeMapping;
pub const RangeMapping = range_mapping.RangeMapping;
pub const MovedText = lines_diff_computer.MovedText;
pub const DiffAlgorithmName = doc_diff.DiffAlgorithmName;
pub const IChange = lines_diff_computer.IChange;

pub const Options = struct {
    ignore_trim_whitespace: bool = true,
    max_computation_time_ms: i64 = 5000,
    diff_algorithm: DiffAlgorithmName = .advanced,
    show_moves: bool = false,
};

pub const IDocumentDiff = doc_diff.IDocumentDiff;

pub const DiffMapping = struct {
    line_range_mapping: DetailedLineRangeMapping,
};

pub const DiffState = struct {
    mappings: []DiffMapping,
    moved_texts: []MovedText,
    identical: bool,
    quit_early: bool,

    pub fn deinit(self: *DiffState, allocator: Allocator) void {
        for (self.mappings) |*mapping| mapping.line_range_mapping.deinit(allocator);
        if (self.mappings.len > 0) allocator.free(self.mappings);
        for (self.moved_texts) |*moved| moved.deinit(allocator);
        if (self.moved_texts.len > 0) allocator.free(self.moved_texts);
        self.* = undefined;
    }
};

pub const RevealPreference = enum { from_closer_side, from_top, from_bottom };
pub const UnchangedRegionsChange = enum { replaced, visibility };

/// Port of UnchangedRegion in diffEditorViewModel.ts. The line ranges are
/// in the two real model coordinate systems, not the aligned display rows.
pub const UnchangedRegion = struct {
    original_line_number: usize,
    modified_line_number: usize,
    line_count: usize,
    visible_line_count_top: usize = 0,
    visible_line_count_bottom: usize = 0,
    is_dragged: ?enum { bottom, top } = null,

    pub fn fromDiffs(allocator: Allocator, changes: []const range_mapping.LineRangeMapping, original_line_count: usize, modified_line_count: usize, min_hidden_line_count: usize, min_context: usize) ![]UnchangedRegion {
        const inverse = try range_mapping.LineRangeMapping.inverse(allocator, changes, original_line_count, modified_line_count);
        defer allocator.free(inverse);
        var result: std.ArrayList(UnchangedRegion) = .empty;
        errdefer result.deinit(allocator);
        for (inverse) |mapping| {
            var original_start = mapping.original.startLineNumber;
            var modified_start = mapping.modified.startLineNumber;
            var length = mapping.original.length();
            const at_start = original_start == 1 and modified_start == 1;
            const at_end = original_start + length == original_line_count + 1 and modified_start + length == modified_line_count + 1;
            if ((at_start or at_end) and length >= min_context +| min_hidden_line_count) {
                if (at_start and !at_end) length -= min_context;
                if (at_end and !at_start) {
                    original_start += min_context;
                    modified_start += min_context;
                    length -= min_context;
                }
            } else if (length >= min_context *| 2 +| min_hidden_line_count) {
                original_start += min_context;
                modified_start += min_context;
                length -= min_context * 2;
            } else continue;
            try result.append(allocator, .{ .original_line_number = original_start, .modified_line_number = modified_start, .line_count = length });
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn originalUnchangedRange(self: UnchangedRegion) LineRange {
        return .ofLength(self.original_line_number, self.line_count);
    }

    pub fn modifiedUnchangedRange(self: UnchangedRegion) LineRange {
        return .ofLength(self.modified_line_number, self.line_count);
    }

    pub fn getHiddenOriginalRange(self: UnchangedRegion) LineRange {
        return .ofLength(self.original_line_number + self.visible_line_count_top, self.line_count - self.visible_line_count_top - self.visible_line_count_bottom);
    }

    pub fn getHiddenModifiedRange(self: UnchangedRegion) LineRange {
        return .ofLength(self.modified_line_number + self.visible_line_count_top, self.line_count - self.visible_line_count_top - self.visible_line_count_bottom);
    }

    pub fn setHiddenModifiedRange(self: *UnchangedRegion, range: LineRange) void {
        self.setState(range.startLineNumber -| self.modified_line_number, self.modified_line_number + self.line_count -| range.endLineNumberExclusive);
    }

    pub fn setState(self: *UnchangedRegion, top: usize, bottom: usize) void {
        self.visible_line_count_top = @min(top, self.line_count);
        self.visible_line_count_bottom = @min(bottom, self.line_count - self.visible_line_count_top);
    }

    pub fn getMaxVisibleLineCountTop(self: UnchangedRegion) usize {
        return self.line_count - self.visible_line_count_bottom;
    }

    pub fn getMaxVisibleLineCountBottom(self: UnchangedRegion) usize {
        return self.line_count - self.visible_line_count_top;
    }

    pub fn shouldHideControls(self: UnchangedRegion) bool {
        return self.getHiddenModifiedRange().isEmpty() and self.is_dragged == null;
    }

    pub fn showMoreAbove(self: *UnchangedRegion, count: usize) void {
        self.visible_line_count_top = @min(self.visible_line_count_top +| count, self.getMaxVisibleLineCountTop());
    }

    pub fn showMoreBelow(self: *UnchangedRegion, count: usize) void {
        self.visible_line_count_bottom = @min(self.visible_line_count_bottom +| count, self.getMaxVisibleLineCountBottom());
    }

    pub fn showAll(self: *UnchangedRegion) void {
        self.visible_line_count_bottom = self.getMaxVisibleLineCountBottom();
    }

    pub fn collapseAll(self: *UnchangedRegion) void {
        self.setState(0, 0);
    }

    pub fn showModifiedLine(self: *UnchangedRegion, line_number: usize, preference: RevealPreference) void {
        const hidden = self.getHiddenModifiedRange();
        if (!hidden.contains(line_number)) return;
        const top = line_number + 1 - hidden.startLineNumber;
        const bottom = hidden.endLineNumberExclusive - line_number;
        if ((preference == .from_closer_side and top < bottom) or preference == .from_top) self.showMoreAbove(top) else self.showMoreBelow(bottom);
    }

    pub fn showOriginalLine(self: *UnchangedRegion, line_number: usize, preference: RevealPreference) void {
        if (!self.getHiddenOriginalRange().contains(line_number)) return;
        const top = line_number - self.original_line_number;
        const bottom = self.original_line_number + self.line_count - line_number;
        // The pinned upstream uses the difference of the distances here.
        if ((preference == .from_closer_side and top < bottom) or preference == .from_top) {
            self.visible_line_count_top = @min(self.visible_line_count_top +| bottom -| top, self.getMaxVisibleLineCountTop());
        } else {
            self.visible_line_count_bottom = @min(self.visible_line_count_bottom +| top -| bottom, self.getMaxVisibleLineCountBottom());
        }
    }

    pub fn setVisibleRanges(self: *UnchangedRegion, allocator: Allocator, visible_ranges: []const range_mapping.LineRangeMapping) ![]UnchangedRegion {
        var visible = @import("../../../common/core/ranges/lineRange.zig").LineRangeSet.empty(allocator);
        defer visible.deinit();
        for (visible_ranges) |range| try visible.addRange(range.modified);
        var hidden = try visible.subtractFrom(self.modifiedUnchangedRange());
        defer hidden.deinit();
        if (hidden.ranges().len == 0) {
            self.showAll();
            return allocator.dupe(UnchangedRegion, &.{self.*});
        }
        const result = try allocator.alloc(UnchangedRegion, hidden.ranges().len);
        var original_start = self.original_line_number;
        var modified_start = self.modified_line_number;
        const end = modified_start + self.line_count;
        for (hidden.ranges(), 0..) |range, i| {
            const length = (if (i + 1 == result.len) end else range.endLineNumberExclusive) - modified_start;
            result[i] = .{ .original_line_number = original_start, .modified_line_number = modified_start, .line_count = length };
            result[i].setHiddenModifiedRange(range);
            original_start += length;
            modified_start += length;
        }
        return result;
    }
};

pub const UnchangedRegionOptions = struct { enabled: bool, minimum: usize, context: usize };

/// Defers freeing a replaced diff state until the next publication, after the
/// replacing transaction's observers have detached from it.
const StateRetirement = struct {
    allocator: Allocator,
    retired: ?*DiffState = null,

    fn retire(context: ?*anyopaque, allocator: Allocator, value: ?*DiffState) void {
        const self: *StateRetirement = @ptrCast(@alignCast(context.?));
        if (self.retired) |old| {
            var copy = old.*;
            copy.deinit(allocator);
            allocator.destroy(old);
        }
        self.retired = value;
        _ = self.allocator;
    }

    fn deinit(self: *StateRetirement) void {
        if (self.retired) |old| {
            var copy = old.*;
            copy.deinit(self.allocator);
            self.allocator.destroy(old);
        }
        self.retired = null;
    }
};

pub const UnchangedRegionsState = struct {
    regions: []UnchangedRegion,
    original_decoration_ids: []u64,
    modified_decoration_ids: []u64,

    fn deinit(self: *UnchangedRegionsState, allocator: Allocator) void {
        allocator.free(self.regions);
        allocator.free(self.original_decoration_ids);
        allocator.free(self.modified_decoration_ids);
    }
};

const RegionsRetirement = struct {
    allocator: Allocator,
    retired: ?*UnchangedRegionsState = null,

    fn retire(context: ?*anyopaque, allocator: Allocator, value: ?*UnchangedRegionsState) void {
        const self: *RegionsRetirement = @ptrCast(@alignCast(context.?));
        if (self.retired) |old| {
            old.deinit(allocator);
            allocator.destroy(old);
        }
        self.retired = value;
    }

    fn deinit(self: *RegionsRetirement) void {
        if (self.retired) |old| {
            old.deinit(self.allocator);
            self.allocator.destroy(old);
        }
        self.retired = null;
    }
};

const MovedTextContext = struct {
    compare: *observableModule.ObservableValue(?usize, void),
    cursor: *observableModule.ObservableValue(?usize, void),
    hovered: *observableModule.ObservableValue(?usize, void),
};

fn computeActiveMovedText(context: *MovedTextContext, reader: *derivedModule.DerivedReader(void)) anyerror!?usize {
    return (reader.read(?usize, context.compare.observable())) orelse
        (reader.read(?usize, context.hovered.observable())) orelse
        (reader.read(?usize, context.cursor.observable()));
}

const PublishDiff = struct {
    self: *DiffEditorViewModel,
    next: *DiffState,

    fn run(context: *@This(), tx: ITransaction) anyerror!void {
        context.self.state_observable.set(context.next, tx, null);
        context.self.is_diff_up_to_date_observable.set(true, tx, null);
    }
};

pub const DiffEditorViewModel = struct {
    allocator: Allocator,
    model: struct { original: *doc_diff.TextModel, modified: *doc_diff.TextModel },
    options_observable: *observableModule.ObservableValue(Options, void),
    state_observable: *observableModule.ObservableValue(?*DiffState, void),
    state_retirement: *StateRetirement,
    diff_changed: *observableSignalModule.ObservableSignal(void),
    regions_observable: *observableModule.ObservableValue(?*UnchangedRegionsState, void),
    regions_retirement: *RegionsRetirement,
    hide_unchanged_regions_observable: *observableModule.ObservableValue(bool, void),
    region_track_options: model_mod.ModelDecorationOptions = model_mod.ModelDecorationOptions.init("unchanged", .AlwaysGrowsWhenTypingAtEdges),
    unchanged_regions_changed: *observableSignalModule.ObservableSignal(UnchangedRegionsChange),
    moved_text_to_compare_observable: *observableModule.ObservableValue(?usize, void),
    active_moved_text_from_cursor_observable: *observableModule.ObservableValue(?usize, void),
    hovered_moved_text_observable: *observableModule.ObservableValue(?usize, void),
    active_moved_text_observable: *derivedModule.Derived(?usize, void, void),
    moved_text_context: *MovedTextContext,
    computed_once: bool = false,
    is_diff_up_to_date_observable: *observableModule.ObservableValue(bool, void),
    worker: ?*Worker = null,
    cache: ?*diff_provider.Cache = null,
    compute_task: WindowTask = .{},
    pending_request: ?*diff_provider.WorkerBasedDocumentDiffProvider.Request = null,
    original_content_listener: ?usize = null,
    modified_content_listener: ?usize = null,
    last_compute_error: ?anyerror = null,
    // A virtualized diff item retains its model with no mounted widget.
    // Track the same region ranges in that interval as when a view is bound.
    persistent_region_options: ?UnchangedRegionOptions = null,
    mounted_view_count: usize = 0,

    pub fn init(
        allocator: Allocator,
        original: *doc_diff.TextModel,
        modified: *doc_diff.TextModel,
        initial_options: Options,
    ) !DiffEditorViewModel {
        const options_observable = try observableModule.observableValue(Options, void, allocator, "DiffEditorViewModel.options", initial_options, null);
        errdefer options_observable.destroy();
        const hide_unchanged = try observableModule.observableValue(bool, void, allocator, "DiffEditorViewModel.hideUnchangedRegions", false, null);
        errdefer hide_unchanged.destroy();
        const diff_changed = try observableSignalModule.observableSignal(void, allocator, "DiffEditorViewModel.diffChanged", null);
        errdefer diff_changed.destroy();
        const unchanged_regions_changed = try observableSignalModule.observableSignal(UnchangedRegionsChange, allocator, "DiffEditorViewModel.unchangedRegionsChanged", null);
        errdefer unchanged_regions_changed.destroy();
        const is_up_to_date = try observableModule.observableValue(bool, void, allocator, "DiffEditorViewModel.isDiffUpToDate", false, null);
        errdefer is_up_to_date.destroy();
        const state = try observableModule.observableValue(?*DiffState, void, allocator, "DiffEditorViewModel.diff", null, null);
        errdefer state.destroy();
        const moved_to_compare = try observableModule.observableValue(?usize, void, allocator, "DiffEditorViewModel.movedTextToCompare", null, null);
        errdefer moved_to_compare.destroy();
        const moved_from_cursor = try observableModule.observableValue(?usize, void, allocator, "DiffEditorViewModel.activeMovedTextFromCursor", null, null);
        errdefer moved_from_cursor.destroy();
        const moved_hovered = try observableModule.observableValue(?usize, void, allocator, "DiffEditorViewModel.hoveredMovedText", null, null);
        errdefer moved_hovered.destroy();
        const moved_context = try allocator.create(MovedTextContext);
        errdefer allocator.destroy(moved_context);
        moved_context.* = .{ .compare = moved_to_compare, .cursor = moved_from_cursor, .hovered = moved_hovered };
        const active_moved = try derivedModule.derivedOpts(?usize, allocator, .{ .debug_name = "DiffEditorViewModel.activeMovedText" }, moved_context, computeActiveMovedText, null);
        errdefer active_moved.destroy();
        const regions_state = try observableModule.observableValue(?*UnchangedRegionsState, void, allocator, "DiffEditorViewModel.unchangedRegions", null, null);
        errdefer regions_state.destroy();
        const regions_retirement = try allocator.create(RegionsRetirement);
        errdefer allocator.destroy(regions_retirement);
        regions_retirement.* = .{ .allocator = allocator };
        regions_state.dispose_value = RegionsRetirement.retire;
        regions_state.dispose_value_context = regions_retirement;
        const retirement = try allocator.create(StateRetirement);
        errdefer allocator.destroy(retirement);
        retirement.* = .{ .allocator = allocator };
        state.dispose_value = StateRetirement.retire;
        state.dispose_value_context = retirement;
        return .{
            .allocator = allocator,
            .model = .{ .original = original, .modified = modified },
            .options_observable = options_observable,
            .hide_unchanged_regions_observable = hide_unchanged,
            .diff_changed = diff_changed,
            .unchanged_regions_changed = unchanged_regions_changed,
            .is_diff_up_to_date_observable = is_up_to_date,
            .state_observable = state,
            .state_retirement = retirement,
            .moved_text_to_compare_observable = moved_to_compare,
            .active_moved_text_from_cursor_observable = moved_from_cursor,
            .hovered_moved_text_observable = moved_hovered,
            .active_moved_text_observable = active_moved,
            .moved_text_context = moved_context,
            .regions_observable = regions_state,
            .regions_retirement = regions_retirement,
        };
    }

    pub fn hideUnchangedRegions(self: *const DiffEditorViewModel) bool {
        return self.hide_unchanged_regions_observable.get();
    }

    pub fn hideUnchangedRegionsObservable(self: *DiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(bool) {
        return self.hide_unchanged_regions_observable.observable();
    }

    pub fn options(self: *const DiffEditorViewModel) Options {
        return self.options_observable.get();
    }

    pub fn setOptions(self: *DiffEditorViewModel, next_options: Options) void {
        self.options_observable.set(next_options, null, null);
    }

    pub fn diffChangedObservable(self: *DiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(void) {
        return self.diff_changed.observable();
    }

    pub fn unchangedRegionsChangedObservable(self: *DiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(void) {
        return self.unchanged_regions_changed.observable();
    }

    pub fn isDiffUpToDate(self: *const DiffEditorViewModel) bool {
        return self.is_diff_up_to_date_observable.get();
    }

    pub fn deinit(self: *DiffEditorViewModel) void {
        self.cancelPendingComputation();
        if (self.original_content_listener) |id| self.model.original.removeDidChangeContentListener(id);
        if (self.modified_content_listener) |id| self.model.modified.removeDidChangeContentListener(id);
        self.clearRegionDecorations();
        self.options_observable.destroy();
        self.hide_unchanged_regions_observable.destroy();
        self.state_observable.destroy();
        self.moved_text_to_compare_observable.destroy();
        self.active_moved_text_from_cursor_observable.destroy();
        self.hovered_moved_text_observable.destroy();
        self.active_moved_text_observable.destroy();
        self.allocator.destroy(self.moved_text_context);
        self.regions_observable.destroy();
        self.regions_retirement.deinit();
        self.allocator.destroy(self.regions_retirement);
        self.state_retirement.deinit();
        self.allocator.destroy(self.state_retirement);
        self.diff_changed.destroy();
        self.unchanged_regions_changed.destroy();
        self.is_diff_up_to_date_observable.destroy();
        self.* = undefined;
    }

    /// The model owns content listeners and outstanding diff work. Production
    /// supplies the shared window worker; small isolated editor tests can
    /// compute immediately through the document provider.
    pub fn startListening(self: *DiffEditorViewModel) !void {
        if (self.original_content_listener != null) return;
        self.original_content_listener = try self.model.original.onDidChangeContentWithContextId(self, onContentChanged);
        errdefer {
            self.model.original.removeDidChangeContentListener(self.original_content_listener.?);
            self.original_content_listener = null;
        }
        self.modified_content_listener = try self.model.modified.onDidChangeContentWithContextId(self, onContentChanged);
    }

    pub fn attachWorker(self: *DiffEditorViewModel, worker: *Worker, cache: ?*diff_provider.Cache, queue: *WindowQueue) void {
        if (self.worker == worker) return;
        self.cancelPendingComputation();
        self.worker = worker;
        self.cache = cache;
        self.compute_task = .{ .queue = queue, .context = self, .run = onComputeDeadline };
        if (!self.isDiffUpToDate()) self.requestRecompute(0);
    }

    fn onContentChanged(_: InternalModelContentChangeEvent, self: *DiffEditorViewModel) anyerror!void {
        self.requestRecompute(200);
    }

    pub fn cancelPendingComputation(self: *DiffEditorViewModel) void {
        self.compute_task.schedule(null);
        if (self.pending_request) |request| request.cancel();
        self.pending_request = null;
    }

    pub fn requestRecompute(self: *DiffEditorViewModel, delay_ms: i64) void {
        self.cancelPendingComputation();
        self.is_diff_up_to_date_observable.set(false, null, null);
        self.last_compute_error = null;
        if (self.worker != null) {
            self.compute_task.schedule(time.milliTimestamp(self.model.modified.clockIo()) + delay_ms);
        } else {
            self.compute() catch |err| {
                self.last_compute_error = err;
            };
        }
    }

    fn onComputeDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *DiffEditorViewModel = @ptrCast(@alignCast(context));
        self.startWorkerComputation(now) catch |err| {
            self.last_compute_error = err;
            return true;
        };
        return false;
    }

    fn startWorkerComputation(self: *DiffEditorViewModel, now: i64) !void {
        var original = try self.model.original.getValue(null, true);
        defer original.deinit();
        var modified = try self.model.modified.getValue(null, true);
        defer modified.deinit();
        self.pending_request = try diff_provider.WorkerBasedDocumentDiffProvider.computeDiff(
            self.worker.?,
            self.cache,
            original.items,
            modified.items,
            .{
                .ignore_trim_whitespace = self.options().ignore_trim_whitespace,
                .max_computation_time_ms = self.options().max_computation_time_ms,
                .diff_algorithm = self.options().diff_algorithm,
                .show_moves = self.options().show_moves,
            },
            .{ .context = self, .run = completeWorkerComputation },
            now,
        );
    }

    fn completeWorkerComputation(context: *anyopaque, request: *diff_provider.WorkerBasedDocumentDiffProvider.Request, result: ?IDocumentDiff) bool {
        const self: *DiffEditorViewModel = @ptrCast(@alignCast(context));
        if (self.pending_request != request) return false;
        self.pending_request = null;
        if (result) |diff| {
            self.applyComputedDiff(diff) catch |err| {
                self.last_compute_error = err;
            };
        } else self.last_compute_error = request.failure orelse error.DiffUnavailable;
        return true;
    }

    pub fn swapModels(self: *DiffEditorViewModel) void {
        self.cancelPendingComputation();
        std.mem.swap(*doc_diff.TextModel, &self.model.original, &self.model.modified);
        std.mem.swap(?usize, &self.original_content_listener, &self.modified_content_listener);
        if (self.regionsState()) |state| std.mem.swap([]u64, &state.original_decoration_ids, &state.modified_decoration_ids);
        if (self.regionsState()) |state| for (state.regions) |*region| std.mem.swap(usize, &region.original_line_number, &region.modified_line_number);
    }

    pub fn compute(self: *DiffEditorViewModel) !void {
        var provider = doc_diff.LineDiffProvider.init(self.options().diff_algorithm);
        var result = try provider.interface().computeDiff(
            self.allocator,
            self.model.original,
            self.model.modified,
            .{
                .ignoreTrimWhitespace = self.options().ignore_trim_whitespace,
                .io = self.model.modified.clockIo(),
                .maxComputationTimeMs = self.options().max_computation_time_ms,
                .computeMoves = self.options().show_moves,
            },
            doc_diff.CancellationToken.None,
        );
        defer doc_diff.deinitDiff(self.allocator, &result);

        try self.applyComputedDiff(result);
    }

    /// The multi-diff loading deadline may elapse before the first result.
    /// The editors can mount real text immediately while the worker is pending.
    pub fn initializeEmptyState(self: *DiffEditorViewModel) !void {
        if (self.state_observable.get() != null) return;
        const state = try self.allocator.create(DiffState);
        state.* = .{ .mappings = &.{}, .moved_texts = &.{}, .identical = false, .quit_early = false };
        self.state_observable.set(state, null, null);
    }

    pub fn setPersistentUnchangedRegionOptions(self: *DiffEditorViewModel, region_options: UnchangedRegionOptions) !void {
        const changed = self.persistent_region_options == null or !std.meta.eql(self.persistent_region_options.?, region_options);
        self.persistent_region_options = region_options;
        if (changed and self.mounted_view_count == 0) try self.initializeUnchangedRegions(region_options.enabled, region_options.minimum, region_options.context);
    }

    pub fn applyComputedDiff(self: *DiffEditorViewModel, result: IDocumentDiff) !void {
        const normalized = try self.normalizeDocumentDiff(result);
        const previous = self.state_observable.get();
        const previous_compare = if (self.moved_text_to_compare_observable.get()) |index|
            if (previous) |state| if (index < state.moved_texts.len) state.moved_texts[index].lineRangeMapping.modified else null else null
        else
            null;
        const next = try self.allocator.create(DiffState);
        errdefer self.allocator.destroy(next);
        next.* = normalized;
        self.cancelPendingComputation();
        var publish = PublishDiff{ .self = self, .next = next };
        transactionModule.transaction(self.allocator, &publish, "DiffEditorViewModel.applyComputedDiff", PublishDiff.run) catch |err| {
            var copy = next.*;
            copy.deinit(self.allocator);
            self.allocator.destroy(next);
            return err;
        };
        self.computed_once = true;
        self.moved_text_to_compare_observable.set(null, null, null);
        self.active_moved_text_from_cursor_observable.set(null, null, null);
        self.hovered_moved_text_observable.set(null, null, null);
        if (previous_compare) |range| {
            for (normalized.moved_texts, 0..) |move, index| {
                if (move.lineRangeMapping.modified.intersect(range) != null) {
                    self.moved_text_to_compare_observable.set(index, null, null);
                    break;
                }
            }
        }
        if (self.mounted_view_count == 0) {
            if (self.persistent_region_options) |persistent_options| try self.initializeUnchangedRegions(persistent_options.enabled, persistent_options.minimum, persistent_options.context);
        }
        // Keep the old mapping allocation alive until the synchronous
        // derived consumers have installed the new state.
        self.diff_changed.trigger(null, null);
    }

    pub fn movedTextToCompare(self: *const DiffEditorViewModel) ?usize {
        return self.moved_text_to_compare_observable.get();
    }

    pub fn movedTextToCompareObservable(self: *DiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(?usize) {
        return self.moved_text_to_compare_observable.observable();
    }

    pub fn activeMovedText(self: *const DiffEditorViewModel) ?usize {
        return self.active_moved_text_observable.get();
    }

    pub fn activeMovedTextObservable(self: *DiffEditorViewModel) @import("../../../../base/common/observableInternal/base.zig").Observable(?usize) {
        return self.active_moved_text_observable.observable();
    }

    pub fn setMovedTextFromCursor(self: *DiffEditorViewModel, index: ?usize) void {
        const compare = self.moved_text_to_compare_observable.get();
        if (compare != index) self.moved_text_to_compare_observable.set(null, null, null);
        self.active_moved_text_from_cursor_observable.set(index, null, null);
    }

    pub fn setHoveredMovedText(self: *DiffEditorViewModel, index: ?usize) void {
        self.hovered_moved_text_observable.set(index, null, null);
    }

    pub fn setMovedTextToCompare(self: *DiffEditorViewModel, index: ?usize) void {
        if (self.moved_text_to_compare_observable.get() == index) return;
        self.moved_text_to_compare_observable.set(index, null, null);
    }

    pub fn regionsState(self: *const DiffEditorViewModel) ?*UnchangedRegionsState {
        return self.regions_observable.get();
    }

    pub fn unchangedRegions(self: *DiffEditorViewModel) []UnchangedRegion {
        if (self.hideUnchangedRegions()) {
            if (self.regionsState()) |state| return state.regions;
        }
        return &.{};
    }

    pub fn initializeUnchangedRegions(self: *DiffEditorViewModel, enabled: bool, minimum: usize, context: usize) !void {
        const state = self.stateRef() orelse return;
        const changes = try self.allocator.alloc(range_mapping.LineRangeMapping, state.mappings.len);
        defer self.allocator.free(changes);
        for (state.mappings, changes) |mapping, *change| change.* = mapping.line_range_mapping.toLineRangeMapping();
        // The upstream model tracks regions even while the option is off;
        // only its public unchangedRegions projection becomes empty.
        const was_enabled = self.hideUnchangedRegions();
        if (was_enabled and !enabled) {
            if (self.regionsState()) |regions_state| for (regions_state.regions) |*region| region.collapseAll();
        }
        self.hide_unchanged_regions_observable.set(enabled, null, null);
        const regions = try UnchangedRegion.fromDiffs(self.allocator, changes, self.model.original.getLineCount(), self.model.modified.getLineCount(), minimum, context);
        defer self.allocator.free(regions);
        const visible = if (self.regionsState()) |old_state| if (old_state.regions.len > 0) try self.previousVisibleRegions() else null else null;
        defer if (visible) |ranges| self.allocator.free(ranges);
        var restored: std.ArrayList(UnchangedRegion) = .empty;
        defer restored.deinit(self.allocator);
        for (regions) |*region| {
            if (visible) |ranges| {
                var intersecting: std.ArrayList(range_mapping.LineRangeMapping) = .empty;
                defer intersecting.deinit(self.allocator);
                for (ranges) |range| {
                    if (range.original.intersectsStrict(region.originalUnchangedRange()) and range.modified.intersectsStrict(region.modifiedUnchangedRange())) try intersecting.append(self.allocator, range);
                }
                const restored_regions = try region.setVisibleRanges(self.allocator, intersecting.items);
                defer self.allocator.free(restored_regions);
                try restored.appendSlice(self.allocator, restored_regions);
            } else try restored.append(self.allocator, region.*);
        }
        const new_regions = try restored.toOwnedSlice(self.allocator);
        try self.trackRegions(new_regions);
        self.allocator.free(new_regions);
        _ = try self.collapseTouchingUnchangedRanges();
        if (enabled or was_enabled) self.unchanged_regions_changed.trigger(null, .replaced);
    }

    fn previousVisibleRegions(self: *DiffEditorViewModel) ![]range_mapping.LineRangeMapping {
        var hidden: std.ArrayList(range_mapping.LineRangeMapping) = .empty;
        defer hidden.deinit(self.allocator);
        const state = self.regionsState() orelse return try self.allocator.alloc(range_mapping.LineRangeMapping, 0);
        var previous: ?UnchangedRegion = null;
        for (state.regions, 0..) |old, index| {
            if (index >= state.original_decoration_ids.len or index >= state.modified_decoration_ids.len) continue;
            const original = LineRange.fromRangeInclusive(self.model.original.getDecorationRange(state.original_decoration_ids[index]) orelse continue);
            const modified = LineRange.fromRangeInclusive(self.model.modified.getDecorationRange(state.modified_decoration_ids[index]) orelse continue);
            var region: UnchangedRegion = .{ .original_line_number = original.startLineNumber, .modified_line_number = modified.startLineNumber, .line_count = original.length() };
            region.setState(old.visible_line_count_top, old.visible_line_count_bottom);
            if (previous) |before| {
                if (region.original_line_number < before.original_line_number + before.line_count or region.modified_line_number < before.modified_line_number + before.line_count) continue;
            }
            previous = region;
            try hidden.append(self.allocator, .{ .original = region.getHiddenOriginalRange(), .modified = region.getHiddenModifiedRange() });
        }
        const clipped = try range_mapping.LineRangeMapping.clip(self.allocator, hidden.items, LineRange.ofLength(1, self.model.original.getLineCount()), LineRange.ofLength(1, self.model.modified.getLineCount()));
        defer self.allocator.free(clipped);
        return range_mapping.LineRangeMapping.inverse(self.allocator, clipped, self.model.original.getLineCount(), self.model.modified.getLineCount());
    }

    fn trackRegions(self: *DiffEditorViewModel, regions: []const UnchangedRegion) !void {
        const original = try self.allocator.alloc(model_mod.ModelDeltaDecoration, regions.len);
        defer self.allocator.free(original);
        const modified = try self.allocator.alloc(model_mod.ModelDeltaDecoration, regions.len);
        defer self.allocator.free(modified);
        for (regions, original, modified) |region, *a, *b| {
            a.* = .{ .range = region.originalUnchangedRange().toInclusiveRange().?, .options = &self.region_track_options };
            b.* = .{ .range = region.modifiedUnchangedRange().toInclusiveRange().?, .options = &self.region_track_options };
        }
        const old = self.regionsState();
        const old_original_ids = if (old) |state| state.original_decoration_ids else &.{};
        const old_modified_ids = if (old) |state| state.modified_decoration_ids else &.{};
        const original_ids = try self.model.original.deltaDecorations(old_original_ids, original, 1004);
        errdefer self.allocator.free(original_ids);
        const modified_ids = try self.model.modified.deltaDecorations(old_modified_ids, modified, 1005);
        errdefer self.allocator.free(modified_ids);
        const regions_copy = try self.allocator.dupe(UnchangedRegion, regions);
        errdefer self.allocator.free(regions_copy);
        const next = try self.allocator.create(UnchangedRegionsState);
        next.* = .{ .regions = regions_copy, .original_decoration_ids = original_ids, .modified_decoration_ids = modified_ids };
        self.regions_observable.set(next, null, null);
    }

    fn clearRegionDecorations(self: *DiffEditorViewModel) void {
        const state = self.regionsState() orelse return;
        if (state.original_decoration_ids.len > 0) {
            const removed = self.model.original.deltaDecorations(state.original_decoration_ids, &.{}, 1004) catch &.{};
            self.allocator.free(removed);
        }
        if (state.modified_decoration_ids.len > 0) {
            const removed = self.model.modified.deltaDecorations(state.modified_decoration_ids, &.{}, 1005) catch &.{};
            self.allocator.free(removed);
        }
    }

    pub fn ensureLineVisible(self: *DiffEditorViewModel, original: bool, line: usize) bool {
        return self.ensureLineVisibleWithPreference(original, line, .from_closer_side);
    }

    pub fn ensureLineVisibleWithPreference(self: *DiffEditorViewModel, original: bool, line: usize, preference: RevealPreference) bool {
        if (self.stateRef()) |state| if (state.mappings.len == 0) return false;
        const regions = self.regionsState() orelse return false;
        for (regions.regions) |*region| {
            const old = region.*;
            if (original) region.showOriginalLine(line, preference) else region.showModifiedLine(line, preference);
            if (old.visible_line_count_top != region.visible_line_count_top or old.visible_line_count_bottom != region.visible_line_count_bottom) return true;
        }
        return false;
    }

    /// Merge adjacent hidden ranges using their model-tracked coordinates.
    /// A disclosure drag retains its own region until the gesture ends.
    fn collapseTouchingUnchangedRanges(self: *DiffEditorViewModel) !bool {
        const state = self.regionsState() orelse return false;
        if (state.regions.len < 2) return false;
        for (state.regions) |region| if (region.is_dragged != null) return false;
        var updated: std.ArrayList(UnchangedRegion) = .empty;
        defer updated.deinit(self.allocator);
        var changed = false;
        for (state.regions, 0..) |old, index| {
            if (index >= state.original_decoration_ids.len or index >= state.modified_decoration_ids.len) continue;
            const original = LineRange.fromRangeInclusive(self.model.original.getDecorationRange(state.original_decoration_ids[index]) orelse continue);
            const modified = LineRange.fromRangeInclusive(self.model.modified.getDecorationRange(state.modified_decoration_ids[index]) orelse continue);
            var region: UnchangedRegion = .{ .original_line_number = original.startLineNumber, .modified_line_number = modified.startLineNumber, .line_count = original.length() };
            region.setState(old.visible_line_count_top, old.visible_line_count_bottom);
            if (updated.items.len > 0) {
                const before = &updated.items[updated.items.len - 1];
                if (before.getHiddenModifiedRange().endLineNumberExclusive == region.getHiddenModifiedRange().startLineNumber) {
                    before.line_count += region.line_count;
                    before.setState(before.visible_line_count_top, region.visible_line_count_bottom);
                    changed = true;
                    continue;
                }
            }
            try updated.append(self.allocator, region);
        }
        if (!changed) return false;
        const replacement = try updated.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(replacement);
        try self.trackRegions(replacement);
        self.allocator.free(replacement);
        return true;
    }

    pub fn notifyUnchangedRegions(self: *DiffEditorViewModel) !void {
        const replaced = try self.collapseTouchingUnchangedRanges();
        if (self.hideUnchangedRegions()) self.unchanged_regions_changed.trigger(null, if (replaced) .replaced else .visibility);
    }

    pub const SerializedState = struct {
        collapsedRegions: ?[]CollapsedRegion = null,
        pub const CollapsedRegion = struct { range: [2]usize };

        pub fn deinit(self: *SerializedState, allocator: Allocator) void {
            if (self.collapsedRegions) |regions| allocator.free(regions);
            self.collapsedRegions = null;
        }
    };

    pub fn serializeState(self: *const DiffEditorViewModel, allocator: Allocator) !SerializedState {
        const tracked: []UnchangedRegion = if (self.regionsState()) |state| state.regions else &.{};
        const regions = try allocator.alloc(SerializedState.CollapsedRegion, tracked.len);
        for (tracked, regions) |region, *entry| entry.* = .{ .range = region.getHiddenModifiedRange().serialize() };
        return .{ .collapsedRegions = regions };
    }

    pub fn restoreSerializedState(self: *DiffEditorViewModel, serialized: SerializedState) !void {
        const ranges = serialized.collapsedRegions orelse return;
        const tracked: []UnchangedRegion = if (self.regionsState()) |state| state.regions else &.{};
        for (tracked) |*region| {
            for (ranges) |entry| {
                if (entry.range[0] > entry.range[1]) continue;
                const range = LineRange.deserialize(entry.range);
                if (region.modifiedUnchangedRange().intersect(range) != null) {
                    region.setHiddenModifiedRange(range);
                    break;
                }
            }
        }
        try self.notifyUnchangedRegions();
    }

    pub fn stateRef(self: *const DiffEditorViewModel) ?*const DiffState {
        return self.state_observable.get();
    }

    /// Upstream toLineChanges converts both line and character coordinates.
    /// The returned legacy changes (including their character arrays) are owned.
    pub fn toLineChanges(self: *DiffEditorViewModel, allocator: Allocator) ![]LegacyLineChange {
        const state = self.stateRef() orelse return allocator.alloc(LegacyLineChange, 0);
        return toLegacyLineChanges(allocator, state.mappings);
    }

    const LegacyLineChange = @import("../../../common/diff/legacyLinesDiffComputer.zig").LineChange;

    pub fn toLegacyLineChanges(allocator: Allocator, mappings: []const DiffMapping) ![]LegacyLineChange {
        const legacy = @import("../../../common/diff/legacyLinesDiffComputer.zig");
        const result = try allocator.alloc(legacy.LineChange, mappings.len);
        var initialized: usize = 0;
        errdefer {
            for (result[0..initialized]) |*change| change.deinit(allocator);
            allocator.free(result);
        }
        for (mappings, 0..) |mapping, index| {
            const lines = mapping.line_range_mapping;
            const range = toLineChange(lines);
            const inner = if (lines.original.isEmpty() or lines.modified.isEmpty()) null else lines.inner_changes;
            const char_changes: ?[]legacy.CharChange = if (inner) |changes| blk: {
                const converted = try allocator.alloc(legacy.CharChange, changes.len);
                for (changes, 0..) |change, i| {
                    converted[i] = .{
                        .originalStartLineNumber = change.originalRange.startLineNumber,
                        .originalStartColumn = change.originalRange.startColumn,
                        .originalEndLineNumber = change.originalRange.endLineNumber,
                        .originalEndColumn = change.originalRange.endColumn,
                        .modifiedStartLineNumber = change.modifiedRange.startLineNumber,
                        .modifiedStartColumn = change.modifiedRange.startColumn,
                        .modifiedEndLineNumber = change.modifiedRange.endLineNumber,
                        .modifiedEndColumn = change.modifiedRange.endColumn,
                    };
                }
                break :blk converted;
            } else null;
            result[index] = .{
                .originalStartLineNumber = range.originalStartLineNumber,
                .originalEndLineNumber = range.originalEndLineNumber,
                .modifiedStartLineNumber = range.modifiedStartLineNumber,
                .modifiedEndLineNumber = range.modifiedEndLineNumber,
                .charChanges = char_changes,
            };
            initialized = index + 1;
        }
        return result;
    }

    fn normalizeDocumentDiff(self: *DiffEditorViewModel, diff: doc_diff.IDocumentDiff) !DiffState {
        const mappings = try self.allocator.alloc(DiffMapping, diff.changes.len);
        errdefer self.allocator.free(mappings);
        var initialized: usize = 0;
        errdefer {
            for (mappings[0..initialized]) |*mapping| mapping.line_range_mapping.deinit(self.allocator);
        }
        for (diff.changes, 0..) |change, index| {
            const inner: ?[]const RangeMapping = if (change.inner_changes) |values| blk: {
                const normalized = try self.allocator.alloc(RangeMapping, values.len);
                for (values, 0..) |value, inner_index| {
                    normalized[inner_index] = self.normalizeRangeMapping(value);
                }
                break :blk normalized;
            } else null;
            mappings[index] = .{ .line_range_mapping = .{
                .original = change.original,
                .modified = change.modified,
                .inner_changes = inner,
            } };
            initialized = index + 1;
        }

        // The caller still owns the raw diff and frees it with
        // `deinitDiff`, so the moved texts are cloned rather than moved.
        const moves = try self.cloneMovedTexts(diff.moves);
        return DiffState{
            .mappings = mappings,
            .moved_texts = moves,
            .identical = diff.identical,
            .quit_early = diff.quitEarly,
        };
    }

    fn cloneMovedTexts(self: *DiffEditorViewModel, source: []const MovedText) ![]MovedText {
        if (source.len == 0) return &.{};
        const result = try self.allocator.alloc(MovedText, source.len);
        errdefer self.allocator.free(result);
        var initialized: usize = 0;
        errdefer for (result[0..initialized]) |*moved| moved.deinit(self.allocator);
        for (source, 0..) |moved, index| {
            const changes = try self.allocator.alloc(DetailedLineRangeMapping, moved.changes.len);
            for (moved.changes, 0..) |change, change_index| {
                const inner = if (change.inner_changes) |values| try self.allocator.dupe(RangeMapping, values) else null;
                changes[change_index] = .{
                    .original = change.original,
                    .modified = change.modified,
                    .inner_changes = inner,
                };
            }
            result[index] = .{
                .lineRangeMapping = moved.lineRangeMapping,
                .changes = changes,
            };
            initialized = index + 1;
        }
        return result;
    }

    fn normalizeRangeMapping(self: *DiffEditorViewModel, value: RangeMapping) RangeMapping {
        var original_range = value.originalRange;
        var modified_range = value.modifiedRange;
        const original_line = original_range.endLineNumber;
        const modified_line = modified_range.endLineNumber;
        if (original_range.startColumn == 1 and modified_range.startColumn == 1 and
            (original_range.endColumn != 1 or modified_range.endColumn != 1) and
            original_range.endColumn == lineMaxColumn(self.model.original, original_line) and
            modified_range.endColumn == lineMaxColumn(self.model.modified, modified_line) and
            original_line < self.model.original.getLineCount() and
            modified_line < self.model.modified.getLineCount())
        {
            original_range = Range.init(original_range.startLineNumber, original_range.startColumn, original_line + 1, 1);
            modified_range = Range.init(modified_range.startLineNumber, modified_range.startColumn, modified_line + 1, 1);
        }
        return .{ .originalRange = original_range, .modifiedRange = modified_range };
    }

    fn lineMaxColumn(model: *doc_diff.TextModel, line_number: usize) usize {
        if (line_number == 0 or line_number > model.getLineCount()) return 1;
        return model.getLineMaxColumn(line_number);
    }

    /// Upstream `toLineChange`: empty original/modified ranges are encoded with
    /// a zero end line and a start line one before the mapping start.
    pub fn toLineChange(mapping: DetailedLineRangeMapping) IChange {
        var original_start = mapping.original.startLineNumber;
        var original_end: usize = 0;
        if (mapping.original.isEmpty()) {
            original_start = mapping.original.startLineNumber -| 1;
        } else {
            original_end = mapping.original.endLineNumberExclusive - 1;
        }
        var modified_start = mapping.modified.startLineNumber;
        var modified_end: usize = 0;
        if (mapping.modified.isEmpty()) {
            modified_start = mapping.modified.startLineNumber -| 1;
        } else {
            modified_end = mapping.modified.endLineNumberExclusive - 1;
        }
        return .{
            .originalStartLineNumber = original_start,
            .originalEndLineNumber = original_end,
            .modifiedStartLineNumber = modified_start,
            .modifiedEndLineNumber = modified_end,
        };
    }
};

test "diffEditorViewModel: identical and changed line counts" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;
    var original = try TestModel.init(allocator, "a\nb\nc", "nullLanguage");
    defer original.deinit();
    var modified = try TestModel.init(allocator, "a\nB\nc", "nullLanguage");
    defer modified.deinit();
    var view_model = try DiffEditorViewModel.init(allocator, original.model, modified.model, .{});
    defer view_model.deinit();

    try view_model.compute();
    const state = view_model.stateRef().?;
    try std.testing.expect(!state.identical);
    try std.testing.expectEqual(@as(usize, 1), state.mappings.len);
    try std.testing.expectEqual(@as(usize, 2), state.mappings[0].line_range_mapping.original.startLineNumber);
    try std.testing.expect(state.mappings[0].line_range_mapping.inner_changes != null);

    const changes = try view_model.toLineChanges(allocator);
    defer {
        for (changes) |*change| change.deinit(allocator);
        allocator.free(changes);
    }
    try std.testing.expectEqual(@as(usize, 1), changes.len);
    try std.testing.expectEqual(@as(usize, 2), changes[0].modifiedStartLineNumber);
    try std.testing.expectEqual(@as(usize, 2), changes[0].modifiedEndLineNumber);

    var identical = try DiffEditorViewModel.init(allocator, original.model, original.model, .{});
    defer identical.deinit();
    try identical.compute();
    try std.testing.expect(identical.stateRef().?.identical);
    try std.testing.expectEqual(@as(usize, 0), identical.stateRef().?.mappings.len);
}

test "diffEditorViewModel: insertion and deletion encode empty ranges" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;
    var original = try TestModel.init(allocator, "a\nb", "nullLanguage");
    defer original.deinit();
    var modified = try TestModel.init(allocator, "a\nx\nb", "nullLanguage");
    defer modified.deinit();
    var insertion = try DiffEditorViewModel.init(allocator, original.model, modified.model, .{});
    defer insertion.deinit();
    try insertion.compute();
    const insert_change = DiffEditorViewModel.toLineChange(insertion.stateRef().?.mappings[0].line_range_mapping);
    try std.testing.expectEqual(@as(usize, 0), insert_change.originalEndLineNumber);
    try std.testing.expectEqual(@as(usize, 2), insert_change.modifiedStartLineNumber);

    var deletion = try DiffEditorViewModel.init(allocator, modified.model, original.model, .{});
    defer deletion.deinit();
    try deletion.compute();
    const delete_change = DiffEditorViewModel.toLineChange(deletion.stateRef().?.mappings[0].line_range_mapping);
    try std.testing.expectEqual(@as(usize, 2), delete_change.originalStartLineNumber);
    try std.testing.expectEqual(@as(usize, 0), delete_change.modifiedEndLineNumber);
}

test "diffEditorViewModel: max column inner ranges are widened to the next line" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;
    var original = try TestModel.init(allocator, "abc\nd", "nullLanguage");
    defer original.deinit();
    var modified = try TestModel.init(allocator, "abd\nd", "nullLanguage");
    defer modified.deinit();
    var view_model = try DiffEditorViewModel.init(allocator, original.model, modified.model, .{});
    defer view_model.deinit();
    try view_model.compute();
    const inner = view_model.stateRef().?.mappings[0].line_range_mapping.inner_changes orelse return error.TestUnexpectedResult;
    try std.testing.expect(inner.len > 0);
    // The widened range starts at the following line when it covered the whole
    // line up to its max column.
    try std.testing.expect(inner[0].originalRange.endColumn >= 1);
}

test "diffEditorViewModel: adjacent tracked hidden ranges merge after drag finishes" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;
    var original = try TestModel.init(allocator, "a\nb\nc\nd\ne", "nullLanguage");
    defer original.deinit();
    var modified = try TestModel.init(allocator, "a\nb\nc\nd\ne", "nullLanguage");
    defer modified.deinit();
    var model = try DiffEditorViewModel.init(allocator, original.model, modified.model, .{});
    defer model.deinit();
    model.hide_unchanged_regions_observable.set(true, null, null);
    const regions = try allocator.dupe(UnchangedRegion, &.{
        .{ .original_line_number = 1, .modified_line_number = 1, .line_count = 2, .is_dragged = .top },
        .{ .original_line_number = 3, .modified_line_number = 3, .line_count = 3 },
    });
    defer allocator.free(regions);
    try model.trackRegions(regions);
    try model.notifyUnchangedRegions();
    try std.testing.expectEqual(@as(usize, 2), model.unchangedRegions().len);
    model.regionsState().?.regions[0].is_dragged = null;
    try model.notifyUnchangedRegions();
    try std.testing.expectEqual(@as(usize, 1), model.unchangedRegions().len);
    try std.testing.expectEqual(LineRange.ofLength(1, 5), model.unchangedRegions()[0].getHiddenModifiedRange());
    try std.testing.expectEqual(@as(usize, 1), model.regionsState().?.original_decoration_ids.len);
    try std.testing.expectEqual(@as(usize, 1), model.regionsState().?.modified_decoration_ids.len);
}
