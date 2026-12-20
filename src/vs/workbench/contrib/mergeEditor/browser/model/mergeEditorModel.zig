// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/mergeEditorModel.ts`.
//
// The model is now built on the ported observable library:
//  * `TextModelDiffs` publishes its state and diff observables.
//  * `modifiedBaseRanges`, the per-range state map, the document mappings,
//    the diff-computing state and the conflict counters are derived
//    observables.
//  * `autorunHandleChanges` restores accepted states from the result diff and
//    handled flags from the accepted states, preserving the upstream change
//    reasons.
//
// Ownership adaptation: JavaScript observables are garbage collected. The port
// keeps old modified-range arrays and state maps for one generation and frees
// them when the next state map is computed (or when the model is destroyed),
// which is after every transaction reaction has detached from the previous
// generation. All observables, reactions and derived values are destroyed in
// dependency order by `deinit`.
//
// Service adaptations are unchanged from the model-first port:
// - `ILanguageService` becomes an optional `*LanguageService`.
// - `IUndoRedoService.pushElement` uses `IMergeEditorUndoRedoService`.
// - `EditorModel` is a minimal upstream-shaped base in this file.
// - `MergeEditorTelemetry` is an empty placeholder until telemetry.ts is ported.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const IdentifiedSingleEditOperation = @import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation;
const String = @import("../../../../../base/common/strings.zig").String;
const LanguageService = @import("../../../../../editor/common/services/languageService.zig").LanguageService;
const EOL = @import("../../../../../editor/common/core/misc/eolCounter.zig").EOL;
const base = @import("../../../../../base/common/observableInternal/base.zig");
const observableValueModule = @import("../../../../../base/common/observableInternal/observables/observableValue.zig");
const derivedModule = @import("../../../../../base/common/observableInternal/observables/derived.zig");
const autorunModule = @import("../../../../../base/common/observableInternal/reactions/autorun.zig");
const changeTracker = @import("../../../../../base/common/observableInternal/changeTracker.zig");
const transactionModule = @import("../../../../../base/common/observableInternal/transaction.zig");
const utils = @import("../../../../../base/common/observableInternal/utils/utils.zig");
const deps = @import("../../../../../base/common/observableInternal/commonFacade/deps.zig");
const DebugNameData = @import("../../../../../base/common/observableInternal/debugName.zig").DebugNameData;
const IMergeDiffComputer = @import("./diffComputer.zig").IMergeDiffComputer;
const MergeEditorLineRange = @import("./lineRange.zig").MergeEditorLineRange;
const MAX_SAFE_INTEGER = @import("./lineRange.zig").MAX_SAFE_INTEGER;
const LineRangeEdit = @import("./editing.zig").LineRangeEdit;
const mapping = @import("./mapping.zig");
const DetailedLineRangeMapping = mapping.DetailedLineRangeMapping;
const DocumentLineRangeMap = mapping.DocumentLineRangeMap;
const DocumentRangeMap = mapping.DocumentRangeMap;
const LineRangeMapping = mapping.LineRangeMapping;
const RangeMapping = mapping.RangeMapping;
const TextModelDiffChangeReason = @import("./textModelDiffs.zig").TextModelDiffChangeReason;
const TextModelDiffs = @import("./textModelDiffs.zig").TextModelDiffs;
const TextModelDiffState = @import("./textModelDiffs.zig").TextModelDiffState;
const modified_base_range = @import("./modifiedBaseRange.zig");
const InputNumber = modified_base_range.InputNumber;
const ModifiedBaseRange = modified_base_range.ModifiedBaseRange;
const ModifiedBaseRangeState = modified_base_range.ModifiedBaseRangeState;
const ModifiedBaseRangeStateKind = modified_base_range.ModifiedBaseRangeStateKind;

const Observable = base.Observable;
const IObserver = base.IObserver;
const IReader = base.IReader;
const ITransaction = base.ITransaction;
const ObservableValue = observableValueModule.ObservableValue;
const Derived = derivedModule.Derived;
const AutorunObserver = autorunModule.AutorunObserver;
const KeepAliveObserver = utils.KeepAliveObserver;

/// Placeholder for upstream `MergeEditorTelemetry` (`../telemetry.ts`).
pub const MergeEditorTelemetry = struct {};

/// Minimal port of `src/vs/workbench/common/editor/editorModel.ts`; the shared
/// Zig base does not exist yet.
pub const EditorModel = struct {
    allocator: Allocator,
    resolved: bool = false,
    disposed: bool = false,
    on_will_dispose: Emitter(void),

    pub fn init(allocator: Allocator) EditorModel {
        return .{ .allocator = allocator, .on_will_dispose = Emitter(void).init(allocator) };
    }

    pub fn deinit(self: *EditorModel) void {
        self.on_will_dispose.deinit();
    }

    pub fn resolve(self: *EditorModel) void {
        self.resolved = true;
    }

    pub fn isResolved(self: *const EditorModel) bool {
        return self.resolved;
    }

    pub fn isDisposed(self: *const EditorModel) bool {
        return self.disposed;
    }

    pub fn dispose(self: *EditorModel) void {
        if (self.disposed) return;
        self.on_will_dispose.fire({}) catch {};
        self.disposed = true;
    }
};

pub const InputData = struct {
    text_model: *TextModel,
    title: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

pub const Options = struct {
    reset_result: bool = false,
};

pub const MergeEditorModelState = enum(u8) {
    initializing = 1,
    upToDate = 2,
    updating = 3,
};

/// Narrow replacement for upstream's `IResourceUndoRedoElement` pushes. The
/// host owns the element after `push_element` returns and must dispose it (or
/// drop every element for a model when `remove_model_elements` is called
/// during model deinit).
pub const ResourceUndoRedoElement = struct {
    context: *anyopaque,
    resource: std.Uri,
    code: []const u8,
    label: []const u8,
    undo_fn: *const fn (context: *anyopaque) void,
    redo_fn: *const fn (context: *anyopaque) void,
    dispose_fn: *const fn (context: *anyopaque) void,

    pub fn undo(self: ResourceUndoRedoElement) void {
        self.undo_fn(self.context);
    }

    pub fn redo(self: ResourceUndoRedoElement) void {
        self.redo_fn(self.context);
    }

    pub fn dispose(self: ResourceUndoRedoElement) void {
        self.dispose_fn(self.context);
    }
};

pub const IMergeEditorUndoRedoService = struct {
    context: *anyopaque,
    push_element: *const fn (context: *anyopaque, element: ResourceUndoRedoElement) void,
    remove_model_elements: *const fn (context: *anyopaque, model: *MergeEditorModel) void,

    pub fn pushElement(self: IMergeEditorUndoRedoService, element: ResourceUndoRedoElement) void {
        self.push_element(self.context, element);
    }

    pub fn removeModelElements(self: IMergeEditorUndoRedoService, model: *MergeEditorModel) void {
        self.remove_model_elements(self.context, model);
    }
};

fn makeDerived(
    comptime T: type,
    allocator: Allocator,
    options: derivedModule.DerivedOptions(T),
    context: anytype,
    comptime compute_fn: fn (@TypeOf(context), *derivedModule.DerivedReader(void)) anyerror!T,
) !*Derived(T, void, void) {
    const Adapter = struct {
        fn run(
            run_context: @TypeOf(context),
            reader: *derivedModule.DerivedReader(void),
            summary: *void,
        ) anyerror!T {
            _ = summary;
            return compute_fn(run_context, reader);
        }
    };
    return Derived(T, void, void).init(allocator, options, context, Adapter.run, null, null);
}

const StateMap = std.AutoHashMap(*ModifiedBaseRange, *ModifiedBaseRangeData);

const ModifiedBaseRangeData = struct {
    const Self = @This();

    allocator: Allocator,
    accepted: *ObservableValue(ModifiedBaseRangeState, void),
    handled_input1: *ObservableValue(bool, void),
    handled_input2: *ObservableValue(bool, void),
    handled: *Derived(bool, void, void),
    computed_from_diffing: bool = false,
    previous_non_diffing_state: ?ModifiedBaseRangeState = null,
    id: u64,

    fn init(allocator: Allocator, id: u64) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        const accepted = try ObservableValue(ModifiedBaseRangeState, void).init(
            allocator,
            DebugNameData.init(null, "BaseRangeState", null),
            ModifiedBaseRangeState.base,
            stateEquals,
            null,
        );
        errdefer accepted.destroy();
        const handled_input1 = try ObservableValue(bool, void).init(
            allocator,
            DebugNameData.init(null, "BaseRangeHandledState.Input1", null),
            false,
            deps.strictEquals(bool),
            null,
        );
        errdefer handled_input1.destroy();
        const handled_input2 = try ObservableValue(bool, void).init(
            allocator,
            DebugNameData.init(null, "BaseRangeHandledState.Input2", null),
            false,
            deps.strictEquals(bool),
            null,
        );
        errdefer handled_input2.destroy();

        self.* = .{
            .allocator = allocator,
            .accepted = accepted,
            .handled_input1 = handled_input1,
            .handled_input2 = handled_input2,
            .handled = undefined,
            .id = id,
        };

        const Compute = struct {
            fn compute(data: *Self, reader: *derivedModule.DerivedReader(void)) !bool {
                return reader.read(bool, data.handled_input1.observable()) and
                    reader.read(bool, data.handled_input2.observable());
            }
        };
        self.handled = try makeDerived(bool, allocator, .{}, self, Compute.compute);
        return self;
    }

    fn deinit(self: *Self) void {
        self.handled.destroy();
        self.handled_input1.destroy();
        self.handled_input2.destroy();
        self.accepted.destroy();
        self.allocator.destroy(self);
    }

    fn handledValue(self: *Self) bool {
        return self.handled.get();
    }

    fn stateEquals(a: ModifiedBaseRangeState, b: ModifiedBaseRangeState) bool {
        return a.equals(b);
    }
};

pub const MergeEditorModel = struct {
    allocator: Allocator,
    editor_model: EditorModel,
    base: *TextModel,
    input1: InputData,
    input2: InputData,
    result_text_model: *TextModel,
    diff_computer: IMergeDiffComputer,
    options: Options,
    telemetry: MergeEditorTelemetry,
    language_service: ?*LanguageService,
    undo_redo_service: ?IMergeEditorUndoRedoService,

    input1_text_model_diffs: *TextModelDiffs,
    input2_text_model_diffs: *TextModelDiffs,
    result_text_model_diffs: *TextModelDiffs,

    modified_base_ranges: *Derived([]ModifiedBaseRange, void, void),
    modified_base_range_result_states: *Derived(*StateMap, void, void),
    input1_result_mapping: *Derived(DocumentLineRangeMap, void, void),
    result_input1_mapping: *Derived(DocumentLineRangeMap, void, void),
    input2_result_mapping: *Derived(DocumentLineRangeMap, void, void),
    result_input2_mapping: *Derived(DocumentLineRangeMap, void, void),
    base_result_mapping: *Derived(DocumentLineRangeMap, void, void),
    result_base_mapping: *Derived(DocumentLineRangeMap, void, void),
    diff_computing_state: *Derived(MergeEditorModelState, void, void),
    input_diff_computing_state: *Derived(MergeEditorModelState, void, void),
    is_up_to_date: *Derived(bool, void, void),
    unhandled_conflicts_count: *Derived(usize, void, void),
    has_unhandled_conflicts: *Derived(bool, void, void),

    keep_states: *KeepAliveObserver(*StateMap),
    keep_input1_mapping: *KeepAliveObserver(DocumentLineRangeMap),
    keep_input2_mapping: *KeepAliveObserver(DocumentLineRangeMap),
    merge_state_autorun: *AutorunObserver(void),

    first_run: bool = true,
    should_recompute_handled_from_accepted: bool = true,
    next_data_id: u64 = 1,

    /// Old derived values are released once the reactions of the replacing
    /// transaction have detached from them (see the file header).
    pending_ranges: ArrayList([]ModifiedBaseRange),
    pending_state_maps: ArrayList(*StateMap),

    initial_result_value: String,
    initialized: bool = false,
    derived_graph_built: bool = false,
    autorun_installed: bool = false,
    tracker_context: ?*TrackerContext = null,

    const Self = @This();
    const TrackerContext = struct { model: *Self };
    const MergeStateTracker = changeTracker.IChangeTracker(void);
    const state_tracker_vtable = MergeStateTracker.VTable{
        .create_change_summary = createChangeSummary,
        .handle_change = trackChange,
    };

    pub fn init(
        allocator: Allocator,
        base_text_model: *TextModel,
        input1: InputData,
        input2: InputData,
        result_text_model: *TextModel,
        diff_computer: IMergeDiffComputer,
        options: Options,
        telemetry: MergeEditorTelemetry,
        language_service: ?*LanguageService,
        undo_redo_service: ?IMergeEditorUndoRedoService,
    ) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .editor_model = EditorModel.init(allocator),
            .base = base_text_model,
            .input1 = input1,
            .input2 = input2,
            .result_text_model = result_text_model,
            .diff_computer = diff_computer,
            .options = options,
            .telemetry = telemetry,
            .language_service = language_service,
            .undo_redo_service = undo_redo_service,
            .input1_text_model_diffs = undefined,
            .input2_text_model_diffs = undefined,
            .result_text_model_diffs = undefined,
            .modified_base_ranges = undefined,
            .modified_base_range_result_states = undefined,
            .input1_result_mapping = undefined,
            .result_input1_mapping = undefined,
            .input2_result_mapping = undefined,
            .result_input2_mapping = undefined,
            .base_result_mapping = undefined,
            .result_base_mapping = undefined,
            .diff_computing_state = undefined,
            .input_diff_computing_state = undefined,
            .is_up_to_date = undefined,
            .unhandled_conflicts_count = undefined,
            .has_unhandled_conflicts = undefined,
            .keep_states = undefined,
            .keep_input1_mapping = undefined,
            .keep_input2_mapping = undefined,
            .merge_state_autorun = undefined,
            .pending_ranges = .empty,
            .pending_state_maps = .empty,
            .initial_result_value = String.Empty,
        };
        var init_stage: u8 = 0;
        errdefer self.deinitPartial(init_stage);

        self.input1_text_model_diffs = try TextModelDiffs.init(allocator, self.base, self.input1.text_model, diff_computer);
        init_stage = 1;
        self.input2_text_model_diffs = try TextModelDiffs.init(allocator, self.base, self.input2.text_model, diff_computer);
        init_stage = 2;
        self.result_text_model_diffs = try TextModelDiffs.init(allocator, self.base, self.result_text_model, diff_computer);
        init_stage = 3;

        try self.buildDerivedGraph();
        init_stage = 4;

        self.initial_result_value = try self.result_text_model.getValue(null, false);
        init_stage = 5;

        // Upstream awaits `initialize()` (reset) before installing the state
        // autorun. Diff computation is synchronous here, so the derived graph
        // is already up to date.
        if (self.options.reset_result) {
            try self.reset();
        }
        init_stage = 6;

        try self.installStateAutorun();
        init_stage = 7;

        self.initialized = true;
        return self;
    }

    fn deinitPartial(self: *Self, init_stage: u8) void {
        if (self.derived_graph_built) {
            self.destroyDerivedGraph();
        } else {
            self.collectGarbage();
        }
        if (init_stage >= 3) self.result_text_model_diffs.deinit();
        if (init_stage >= 2) self.input2_text_model_diffs.deinit();
        if (init_stage >= 1) self.input1_text_model_diffs.deinit();
        if (init_stage >= 5) self.initial_result_value.deinit();
        self.pending_ranges.deinit(self.allocator);
        self.pending_state_maps.deinit(self.allocator);
        self.editor_model.deinit();
        self.allocator.destroy(self);
    }

    /// Upstream `EditorModel.dispose` hook. Full ownership teardown is `deinit`
    /// because Zig object allocation is explicit.
    pub fn dispose(self: *Self) void {
        self.editor_model.dispose();
    }

    pub fn deinit(self: *Self) void {
        if (self.undo_redo_service) |service| service.removeModelElements(self);
        self.editor_model.dispose();
        self.destroyDerivedGraph();
        self.input1_text_model_diffs.deinit();
        self.input2_text_model_diffs.deinit();
        self.result_text_model_diffs.deinit();
        self.pending_ranges.deinit(self.allocator);
        self.pending_state_maps.deinit(self.allocator);
        self.initial_result_value.deinit();
        self.editor_model.deinit();
        self.allocator.destroy(self);
    }

    fn isUpToDateState(_: *Self, state: MergeEditorModelState) bool {
        return state == .upToDate;
    }

    fn buildDerivedGraph(self: *Self) !void {
        self.modified_base_ranges = try makeDerived([]ModifiedBaseRange, self.allocator, .{
            .dispose_value = disposeModifiedBaseRanges,
            .dispose_value_context = self,
        }, self, computeModifiedBaseRanges);
        errdefer self.modified_base_ranges.destroy();

        self.modified_base_range_result_states = try makeDerived(*StateMap, self.allocator, .{
            .dispose_value = disposeStateMap,
            .dispose_value_context = self,
        }, self, computeStateMap);
        errdefer self.modified_base_range_result_states.destroy();

        self.input1_result_mapping = try makeDerived(DocumentLineRangeMap, self.allocator, .{ .dispose_value = disposeMapping }, self, computeInput1ResultMapping);
        errdefer self.input1_result_mapping.destroy();
        self.result_input1_mapping = try makeDerived(DocumentLineRangeMap, self.allocator, .{ .dispose_value = disposeMapping }, self, computeResultInput1Mapping);
        errdefer self.result_input1_mapping.destroy();
        self.input2_result_mapping = try makeDerived(DocumentLineRangeMap, self.allocator, .{ .dispose_value = disposeMapping }, self, computeInput2ResultMapping);
        errdefer self.input2_result_mapping.destroy();
        self.result_input2_mapping = try makeDerived(DocumentLineRangeMap, self.allocator, .{ .dispose_value = disposeMapping }, self, computeResultInput2Mapping);
        errdefer self.result_input2_mapping.destroy();
        self.base_result_mapping = try makeDerived(DocumentLineRangeMap, self.allocator, .{ .dispose_value = disposeMapping }, self, computeBaseResultMapping);
        errdefer self.base_result_mapping.destroy();
        self.result_base_mapping = try makeDerived(DocumentLineRangeMap, self.allocator, .{ .dispose_value = disposeMapping }, self, computeResultBaseMapping);
        errdefer self.result_base_mapping.destroy();

        self.diff_computing_state = try makeDerived(MergeEditorModelState, self.allocator, .{}, self, computeDiffComputingState);
        errdefer self.diff_computing_state.destroy();
        self.input_diff_computing_state = try makeDerived(MergeEditorModelState, self.allocator, .{}, self, computeInputDiffComputingState);
        errdefer self.input_diff_computing_state.destroy();
        self.is_up_to_date = try makeDerived(bool, self.allocator, .{}, self, computeIsUpToDate);
        errdefer self.is_up_to_date.destroy();
        self.unhandled_conflicts_count = try makeDerived(usize, self.allocator, .{}, self, computeUnhandledConflictsCount);
        errdefer self.unhandled_conflicts_count.destroy();
        self.has_unhandled_conflicts = try makeDerived(bool, self.allocator, .{}, self, computeHasUnhandledConflicts);
        errdefer self.has_unhandled_conflicts.destroy();

        self.keep_states = try utils.keepObserved(*StateMap, self.allocator, self.modified_base_range_result_states.observable());
        errdefer self.keep_states.destroy();
        self.keep_input1_mapping = try utils.keepObserved(DocumentLineRangeMap, self.allocator, self.input1_result_mapping.observable());
        errdefer self.keep_input1_mapping.destroy();
        self.keep_input2_mapping = try utils.keepObserved(DocumentLineRangeMap, self.allocator, self.input2_result_mapping.observable());
        errdefer self.keep_input2_mapping.destroy();
        self.derived_graph_built = true;
    }

    fn destroyTrackerContext(self: *Self) void {
        if (self.tracker_context) |context| {
            self.allocator.destroy(context);
            self.tracker_context = null;
        }
    }

    fn destroyDerivedGraph(self: *Self) void {
        self.keep_input2_mapping.destroy();
        self.keep_input1_mapping.destroy();
        self.keep_states.destroy();
        if (self.autorun_installed) {
            self.merge_state_autorun.destroy();
            self.destroyTrackerContext();
        }
        self.has_unhandled_conflicts.destroy();
        self.unhandled_conflicts_count.destroy();
        self.is_up_to_date.destroy();
        self.input_diff_computing_state.destroy();
        self.diff_computing_state.destroy();
        self.result_base_mapping.destroy();
        self.base_result_mapping.destroy();
        self.result_input2_mapping.destroy();
        self.input2_result_mapping.destroy();
        self.result_input1_mapping.destroy();
        self.input1_result_mapping.destroy();
        self.modified_base_range_result_states.destroy();
        self.modified_base_ranges.destroy();
        self.collectGarbage();
    }

    fn collectGarbage(self: *Self) void {
        for (self.pending_state_maps.items) |state_map| self.freeStateMap(state_map);
        self.pending_state_maps.clearRetainingCapacity();
        for (self.pending_ranges.items) |ranges| ModifiedBaseRange.freeRanges(self.allocator, ranges);
        self.pending_ranges.clearRetainingCapacity();
    }

    fn freeStateMap(self: *Self, state_map: *StateMap) void {
        var iterator = state_map.valueIterator();
        while (iterator.next()) |data| data.*.deinit();
        state_map.deinit();
        self.allocator.destroy(state_map);
    }

    fn installStateAutorun(self: *Self) !void {
        const tracker_context = try self.allocator.create(TrackerContext);
        errdefer self.allocator.destroy(tracker_context);
        tracker_context.* = .{ .model = self };

        const tracker = MergeStateTracker{ .context = tracker_context, .vtable = &state_tracker_vtable };

        const Runner = struct {
            fn run(model: *Self, reader: *autorunModule.AutorunReader, summary: *void) anyerror!void {
                _ = summary;
                try model.recomputeStateFromResult(reader);
            }
        };
        self.merge_state_autorun = try autorunModule.autorunHandleChanges(
            void,
            self.allocator,
            .{},
            tracker,
            self,
            Runner.run,
        );
        self.tracker_context = tracker_context;
        self.autorun_installed = true;
    }

    fn createChangeSummary(_: *anyopaque, _: ?*const void) void {}

    fn trackChange(context: *anyopaque, change_context: changeTracker.IChangeContext, _: *void) anyerror!bool {
        const tracker_context: *TrackerContext = @ptrCast(@alignCast(context));
        const model = tracker_context.model;
        if (change_context.didChange(model.modified_base_range_result_states.observable().erased)) {
            model.should_recompute_handled_from_accepted = true;
        }
        if (change_context.didChange(model.result_text_model_diffs.diffs().erased)) {
            const reason = change_context.changeAs(TextModelDiffChangeReason);
            return if (reason) |r| r.* == .textChange else false;
        }
        return true;
    }

    pub fn resolve(self: *Self) void {
        self.editor_model.resolve();
    }

    pub fn isResolved(self: *const Self) bool {
        return self.editor_model.isResolved();
    }

    pub fn isDisposed(self: *const Self) bool {
        return self.editor_model.isDisposed();
    }

    pub fn onWillDispose(self: *Self) *Emitter(void) {
        return &self.editor_model.on_will_dispose;
    }

    pub fn isInitialized(self: *const Self) bool {
        return self.initialized;
    }

    // Derived computations.

    fn computeModifiedBaseRanges(self: *Self, reader: *derivedModule.DerivedReader(void)) ![]ModifiedBaseRange {
        const input1_diffs = self.input1_text_model_diffs.diffs().read(reader);
        const input2_diffs = self.input2_text_model_diffs.diffs().read(reader);
        return ModifiedBaseRange.fromDiffs(
            self.allocator,
            input1_diffs,
            input2_diffs,
            self.base,
            self.input1.text_model,
            self.input2.text_model,
        );
    }

    fn disposeModifiedBaseRanges(context: ?*anyopaque, allocator: Allocator, ranges: []ModifiedBaseRange) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.pending_ranges.append(self.allocator, ranges) catch {
            ModifiedBaseRange.freeRanges(allocator, ranges);
        };
    }

    fn computeStateMap(self: *Self, reader: *derivedModule.DerivedReader(void)) !*StateMap {
        // The previous generation is no longer observed by reactions.
        self.collectGarbage();
        const ranges = self.modified_base_ranges.observable().read(reader);
        const state_map = try self.allocator.create(StateMap);
        errdefer self.allocator.destroy(state_map);
        state_map.* = StateMap.init(self.allocator);
        errdefer state_map.deinit();
        try state_map.ensureTotalCapacity(@intCast(ranges.len));
        errdefer {
            var cleanup_iterator = state_map.valueIterator();
            while (cleanup_iterator.next()) |data| data.*.deinit();
        }
        for (ranges) |*range| {
            const data = try ModifiedBaseRangeData.init(self.allocator, self.next_data_id);
            self.next_data_id += 1;
            state_map.putAssumeCapacity(range, data);
        }
        return state_map;
    }

    fn disposeStateMap(context: ?*anyopaque, _: Allocator, state_map: *StateMap) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.pending_state_maps.append(self.allocator, state_map) catch {
            var iterator = state_map.valueIterator();
            while (iterator.next()) |data| data.*.deinit();
            state_map.deinit();
            self.allocator.destroy(state_map);
        };
    }

    fn computeInput1ResultMapping(self: *Self, reader: *derivedModule.DerivedReader(void)) !DocumentLineRangeMap {
        const input_diffs = self.input1_text_model_diffs.diffs().read(reader);
        const result_diffs = self.result_text_model_diffs.diffs().read(reader);
        return self.getInputResultMapping(input_diffs, result_diffs, self.input1.text_model.getLineCount());
    }

    fn computeInput2ResultMapping(self: *Self, reader: *derivedModule.DerivedReader(void)) !DocumentLineRangeMap {
        const input_diffs = self.input2_text_model_diffs.diffs().read(reader);
        const result_diffs = self.result_text_model_diffs.diffs().read(reader);
        return self.getInputResultMapping(input_diffs, result_diffs, self.input2.text_model.getLineCount());
    }

    fn computeResultInput1Mapping(self: *Self, reader: *derivedModule.DerivedReader(void)) !DocumentLineRangeMap {
        const forward = self.input1_result_mapping.observable().read(reader);
        var copy = forward;
        return copy.reverse(self.allocator);
    }

    fn computeResultInput2Mapping(self: *Self, reader: *derivedModule.DerivedReader(void)) !DocumentLineRangeMap {
        const forward = self.input2_result_mapping.observable().read(reader);
        var copy = forward;
        return copy.reverse(self.allocator);
    }

    fn computeBaseResultMapping(self: *Self, reader: *derivedModule.DerivedReader(void)) !DocumentLineRangeMap {
        const result_diffs = self.result_text_model_diffs.diffs().read(reader);
        return self.getBaseResultMapping(result_diffs);
    }

    fn computeResultBaseMapping(self: *Self, reader: *derivedModule.DerivedReader(void)) !DocumentLineRangeMap {
        const forward = self.base_result_mapping.observable().read(reader);
        var copy = forward;
        return copy.reverse(self.allocator);
    }

    fn disposeMapping(_: ?*anyopaque, allocator: Allocator, value: DocumentLineRangeMap) void {
        var copy = value;
        copy.deinit(allocator);
    }

    fn computeDiffComputingState(self: *Self, reader: *derivedModule.DerivedReader(void)) !MergeEditorModelState {
        const states = [_]TextModelDiffState{
            self.result_text_model_diffs.state().read(reader),
            self.input1_text_model_diffs.state().read(reader),
            self.input2_text_model_diffs.state().read(reader),
        };
        return combineDiffComputingState(&states);
    }

    fn computeInputDiffComputingState(self: *Self, reader: *derivedModule.DerivedReader(void)) !MergeEditorModelState {
        const states = [_]TextModelDiffState{
            self.input1_text_model_diffs.state().read(reader),
            self.input2_text_model_diffs.state().read(reader),
        };
        return combineDiffComputingState(&states);
    }

    fn computeIsUpToDate(self: *Self, reader: *derivedModule.DerivedReader(void)) !bool {
        return self.diff_computing_state.observable().read(reader) == .upToDate;
    }

    fn computeUnhandledConflictsCount(self: *Self, reader: *derivedModule.DerivedReader(void)) !usize {
        const states = self.modified_base_range_result_states.observable().read(reader);
        var unhandled: usize = 0;
        var iterator = states.valueIterator();
        while (iterator.next()) |data| {
            if (!data.*.handled.observable().read(reader)) unhandled += 1;
        }
        return unhandled;
    }

    fn computeHasUnhandledConflicts(self: *Self, reader: *derivedModule.DerivedReader(void)) !bool {
        return (self.unhandled_conflicts_count.observable().read(reader)) > 0;
    }

    fn combineDiffComputingState(states: []const TextModelDiffState) MergeEditorModelState {
        for (states) |state| {
            if (state == .initializing) return .initializing;
        }
        for (states) |state| {
            if (state == .updating) return .updating;
        }
        return .upToDate;
    }

    fn recomputeStateFromResult(self: *Self, reader: anytype) !void {
        // Upstream's autorun reads these dependencies before the transaction.
        const states = self.modified_base_range_result_states.observable().read(reader);
        if (!self.is_up_to_date.observable().read(reader)) return;
        const result_diffs = self.result_text_model_diffs.diffs().read(reader);

        const Tx = struct {
            model: *Self,
            states: *StateMap,
            result_diffs: []const DetailedLineRangeMapping,
            fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                try ctx.model.updateBaseRangeAcceptedState(ctx.result_diffs, ctx.states, tx);
                if (ctx.model.should_recompute_handled_from_accepted) {
                    ctx.model.should_recompute_handled_from_accepted = false;
                    var iterator = ctx.states.valueIterator();
                    while (iterator.next()) |data| {
                        const state = data.*.accepted.get();
                        const handled = !(state.kind == .base or state.kind == .unrecognized);
                        data.*.handled_input1.set(handled, tx, null);
                        data.*.handled_input2.set(handled, tx, null);
                    }
                }
            }
        };
        var tx_ctx = Tx{ .model = self, .states = states, .result_diffs = result_diffs };
        try transactionModule.transaction(self.allocator, &tx_ctx, "Merge Editor Model: Recompute State", Tx.run);
    }

    fn updateBaseRangeAcceptedState(
        self: *Self,
        result_diffs: []const DetailedLineRangeMapping,
        states: *StateMap,
        tx: ITransaction,
    ) !void {
        var right_index: usize = 0;
        for (self.modifiedBaseRangesMutable()) |*base_range| {
            const data = states.get(base_range) orelse continue;
            while (right_index < result_diffs.len and
                compareBaseRangeAndDiff(base_range, result_diffs[right_index]) > 0)
            {
                right_index += 1;
            }
            const equal_start = right_index;
            while (right_index < result_diffs.len and
                compareBaseRangeAndDiff(base_range, result_diffs[right_index]) == 0)
            {
                right_index += 1;
            }
            const touching = result_diffs[equal_start..right_index];

            const new_state = try self.computeState(base_range, touching);
            const old_state = data.accepted.get();
            if (!old_state.equals(new_state)) {
                if (!self.first_run and !data.computed_from_diffing) {
                    // Don't set this on the first run - the first run might be
                    // used to restore state.
                    data.computed_from_diffing = true;
                    data.previous_non_diffing_state = old_state;
                }
                data.accepted.set(new_state, tx, null);
            }
        }
        if (self.first_run) {
            self.first_run = false;
        }
    }

    fn computeState(
        self: *Self,
        base_range: *ModifiedBaseRange,
        conflicting_diffs: []const DetailedLineRangeMapping,
    ) !ModifiedBaseRangeState {
        if (conflicting_diffs.len == 0) {
            return ModifiedBaseRangeState.base;
        }

        const conflicting_edits = try self.allocator.alloc(LineRangeEdit, conflicting_diffs.len);
        var initialized: usize = 0;
        defer {
            for (conflicting_edits[0..initialized]) |*edit| edit.deinit(self.allocator);
            self.allocator.free(conflicting_edits);
        }
        for (conflicting_diffs, 0..) |diff, i| {
            conflicting_edits[i] = try diff.getLineEdit(self.allocator);
            initialized += 1;
        }

        if (try self.editsAgreeWithDiffs(conflicting_edits, base_range.input1_diffs)) {
            return ModifiedBaseRangeState.base.withInputValue(.input1, true, false);
        }
        if (try self.editsAgreeWithDiffs(conflicting_edits, base_range.input2_diffs)) {
            return ModifiedBaseRangeState.base.withInputValue(.input2, true, false);
        }

        const states = [_]ModifiedBaseRangeState{
            ModifiedBaseRangeState.base.withInputValue(.input1, true, false).withInputValue(.input2, true, true),
            ModifiedBaseRangeState.base.withInputValue(.input2, true, false).withInputValue(.input1, true, true),
            ModifiedBaseRangeState.base.withInputValue(.input1, true, false).withInputValue(.input2, true, false),
            ModifiedBaseRangeState.base.withInputValue(.input2, true, false).withInputValue(.input1, true, false),
        };

        for (states) |state| {
            const edit_result = try base_range.getEditForBase(state);
            if (edit_result.edit) |edit| {
                defer edit.deinit(self.allocator);
                const result_range = self.result_text_model_diffs.getResultLineRange(base_range.base_range, null);
                const existing_lines = try result_range.getLines(self.allocator, self.result_text_model);
                defer MergeEditorLineRange.freeLines(self.allocator, existing_lines);

                if (lineArraysEqual(edit.new_lines, existing_lines)) {
                    return state;
                }
            }
        }

        return ModifiedBaseRangeState.unrecognized;
    }

    fn editsAgreeWithDiffs(
        self: *Self,
        edits: []const LineRangeEdit,
        diffs: []const DetailedLineRangeMapping,
    ) !bool {
        if (edits.len != diffs.len) return false;
        for (edits, diffs) |edit, diff| {
            const diff_edit = try diff.getLineEdit(self.allocator);
            defer diff_edit.deinit(self.allocator);
            if (!edit.equals(diff_edit)) return false;
        }
        return true;
    }

    fn getInputResultMapping(
        self: *Self,
        input_lines_diffs: []const DetailedLineRangeMapping,
        result_diffs: []const DetailedLineRangeMapping,
        input_line_count: usize,
    ) !DocumentLineRangeMap {
        var input_mappings = try self.allocator.alloc(LineRangeMapping, input_lines_diffs.len);
        defer self.allocator.free(input_mappings);
        for (input_lines_diffs, 0..) |diff, i| {
            input_mappings[i] = .{ .input_range = diff.input_range, .output_range = diff.output_range };
        }
        var result_mappings = try self.allocator.alloc(LineRangeMapping, result_diffs.len);
        defer self.allocator.free(result_mappings);
        for (result_diffs, 0..) |diff, i| {
            result_mappings[i] = .{ .input_range = diff.input_range, .output_range = diff.output_range };
        }

        var map = try DocumentLineRangeMap.betweenOutputs(
            self.allocator,
            input_mappings,
            result_mappings,
            @intCast(input_line_count),
        );
        defer map.deinit(self.allocator);

        const mapped = try self.allocator.alloc(LineRangeMapping, map.line_range_mappings.len);
        for (map.line_range_mappings, 0..) |line_mapping, i| {
            mapped[i] = if (line_mapping.input_range.isEmpty() or line_mapping.output_range.isEmpty())
                LineRangeMapping{
                    .input_range = line_mapping.input_range.deltaStart(-1),
                    .output_range = line_mapping.output_range.deltaStart(-1),
                }
            else
                line_mapping;
        }
        return DocumentLineRangeMap.initOwned(mapped, map.input_line_count);
    }

    fn getBaseResultMapping(self: *Self, result_diffs: []const DetailedLineRangeMapping) !DocumentLineRangeMap {
        var result_mappings = try self.allocator.alloc(LineRangeMapping, result_diffs.len);
        defer self.allocator.free(result_mappings);
        for (result_diffs, 0..) |diff, i| {
            result_mappings[i] = .{ .input_range = diff.input_range, .output_range = diff.output_range };
        }

        const map = DocumentLineRangeMap.init(result_mappings, -1);
        const mapped = try self.allocator.alloc(LineRangeMapping, map.line_range_mappings.len);
        for (map.line_range_mappings, 0..) |line_mapping, i| {
            mapped[i] = if (line_mapping.input_range.isEmpty() or line_mapping.output_range.isEmpty())
                LineRangeMapping{
                    .input_range = line_mapping.input_range.deltaStart(-1),
                    .output_range = line_mapping.output_range.deltaStart(-1),
                }
            else
                line_mapping;
        }
        return DocumentLineRangeMap.initOwned(mapped, map.input_line_count);
    }

    // Public observable accessors (upstream field names).

    pub fn modifiedBaseRangesObservable(self: *Self) Observable([]ModifiedBaseRange) {
        return self.modified_base_ranges.observable();
    }

    pub fn modifiedBaseRanges(self: *Self) []const ModifiedBaseRange {
        return self.modified_base_ranges.observable().get();
    }

    pub fn modifiedBaseRangesMutable(self: *Self) []ModifiedBaseRange {
        return self.modified_base_ranges.observable().get();
    }

    fn statesMap(self: *Self) *StateMap {
        return self.modified_base_range_result_states.observable().get();
    }

    pub fn input1ResultMapping(self: *Self) *Derived(DocumentLineRangeMap, void, void) {
        return self.input1_result_mapping;
    }

    pub fn input2ResultMapping(self: *Self) *Derived(DocumentLineRangeMap, void, void) {
        return self.input2_result_mapping;
    }

    pub fn baseResultMapping(self: *Self) *Derived(DocumentLineRangeMap, void, void) {
        return self.base_result_mapping;
    }

    pub fn diffComputingState(self: *Self) MergeEditorModelState {
        return self.diff_computing_state.observable().get();
    }

    pub fn inputDiffComputingState(self: *Self) MergeEditorModelState {
        return self.input_diff_computing_state.observable().get();
    }

    pub fn isUpToDate(self: *Self) bool {
        return self.is_up_to_date.observable().get();
    }

    pub fn baseInput1Diffs(self: *Self) []const DetailedLineRangeMapping {
        return self.input1_text_model_diffs.diffsValue();
    }

    pub fn baseInput2Diffs(self: *Self) []const DetailedLineRangeMapping {
        return self.input2_text_model_diffs.diffsValue();
    }

    pub fn baseResultDiffs(self: *Self) []const DetailedLineRangeMapping {
        return self.result_text_model_diffs.diffsValue();
    }

    pub fn isApplyingEditInResult(self: *Self) bool {
        return self.result_text_model_diffs.isApplyingChange();
    }

    pub fn getLineRangeInResult(self: *Self, base_range: MergeEditorLineRange) MergeEditorLineRange {
        return self.result_text_model_diffs.getResultLineRange(base_range, null);
    }

    fn baseInputDiffs(self: *Self, input_number: InputNumber) []const DetailedLineRangeMapping {
        return if (input_number == .input1) self.baseInput1Diffs() else self.baseInput2Diffs();
    }

    pub fn computeAutoMergedResult(self: *Self) !String {
        var base_lines = try self.base.getLinesContent();
        defer {
            for (base_lines.items) |*line| line.deinit();
            base_lines.deinit(self.allocator);
        }
        var input1_lines = try self.input1.text_model.getLinesContent();
        defer {
            for (input1_lines.items) |*line| line.deinit();
            input1_lines.deinit(self.allocator);
        }
        var input2_lines = try self.input2.text_model.getLinesContent();
        defer {
            for (input2_lines.items) |*line| line.deinit();
            input2_lines.deinit(self.allocator);
        }

        var result_lines: std.ArrayList([]const u8) = .empty;
        defer result_lines.deinit(self.allocator);

        var base_start_line_number: usize = 1;
        for (self.modifiedBaseRanges()) |*base_range| {
            try appendLinesToResult(self.allocator, &result_lines, base_lines.items, MergeEditorLineRange.fromLineNumbers(
                base_start_line_number,
                base_range.base_range.startLineNumber,
            ));
            base_start_line_number = base_range.base_range.endLineNumberExclusive;

            if (base_range.input1_diffs.len == 0) {
                try appendLinesToResult(self.allocator, &result_lines, input2_lines.items, base_range.input2_range);
            } else if (base_range.input2_diffs.len == 0) {
                try appendLinesToResult(self.allocator, &result_lines, input1_lines.items, base_range.input1_range);
            } else if (base_range.is_equal_change) {
                try appendLinesToResult(self.allocator, &result_lines, input1_lines.items, base_range.input1_range);
            } else {
                try appendLinesToResult(self.allocator, &result_lines, base_lines.items, base_range.base_range);
            }
        }
        try appendLinesToResult(self.allocator, &result_lines, base_lines.items, MergeEditorLineRange.fromLineNumbers(
            base_start_line_number,
            base_lines.items.len + 1,
        ));

        return joinLinesWithEol(self.allocator, result_lines.items, self.result_text_model.getEOL());
    }

    pub fn reset(self: *Self) !void {
        if (self.inputDiffComputingState() != .upToDate) {
            return error.DiffComputing;
        }

        const Tx = struct {
            model: *Self,
            fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                try ctx.model.resetImpl(tx);
            }
        };
        var tx_ctx = Tx{ .model = self };
        try transactionModule.transaction(self.allocator, &tx_ctx, "Set initial state", Tx.run);
    }

    fn resetImpl(self: *Self, tx: ITransaction) !void {
        const states = self.statesMap();
        for (self.modifiedBaseRangesMutable()) |*range| {
            const data = states.get(range) orelse continue;

            var new_state: ModifiedBaseRangeState = undefined;
            var handled = false;
            if (range.input1_diffs.len == 0) {
                new_state = ModifiedBaseRangeState.base.withInputValue(.input2, true, false);
                handled = true;
            } else if (range.input2_diffs.len == 0) {
                new_state = ModifiedBaseRangeState.base.withInputValue(.input1, true, false);
                handled = true;
            } else if (range.is_equal_change) {
                new_state = ModifiedBaseRangeState.base.withInputValue(.input1, true, false);
                handled = true;
            } else {
                new_state = ModifiedBaseRangeState.base;
                handled = false;
            }

            data.accepted.set(new_state, tx, null);
            data.computed_from_diffing = false;
            data.previous_non_diffing_state = null;
            data.handled_input1.set(handled, tx, null);
            data.handled_input2.set(handled, tx, null);
        }

        const auto_merged = try self.computeAutoMergedResult();
        var operations = [_]IdentifiedSingleEditOperation{.init(
            Range.init(1, 1, MAX_SAFE_INTEGER, 1),
            auto_merged,
        )};
        _ = try self.result_text_model.pushEditOperations(null, &operations, null, null);
    }

    pub fn hasBaseRange(self: *Self, base_range: *ModifiedBaseRange) bool {
        return self.statesMap().contains(base_range);
    }

    pub fn getState(self: *Self, base_range: *ModifiedBaseRange) !ModifiedBaseRangeState {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        return data.accepted.get();
    }

    pub fn getStateObservable(self: *Self, base_range: *ModifiedBaseRange) !Observable(ModifiedBaseRangeState) {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        return data.accepted.observable();
    }

    pub fn setState(
        self: *Self,
        base_range: *ModifiedBaseRange,
        state: ModifiedBaseRangeState,
        mark_input_as_handled: bool,
        push_stack_element: bool,
        tx: ?ITransaction,
    ) !void {
        _ = mark_input_as_handled;
        _ = push_stack_element;
        if (!self.isUpToDate()) return error.BugIndicatingError;

        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;

        const conflicting_diffs = try self.result_text_model_diffs.findTouchingDiffs(base_range.base_range);
        defer self.allocator.free(conflicting_diffs);
        try self.result_text_model_diffs.removeDiffs(conflicting_diffs, tx);

        const edit_result = try base_range.getEditForBase(state);
        defer if (edit_result.edit) |edit| edit.deinit(self.allocator);

        data.accepted.set(edit_result.effective_state, tx, null);
        data.previous_non_diffing_state = null;
        data.computed_from_diffing = false;

        const input1_handled = data.handled_input1.get();
        const input2_handled = data.handled_input2.get();
        if (!input1_handled or !input2_handled) {
            self.pushMarkAsHandledUndoElement(data, input1_handled, input2_handled);
        }

        if (edit_result.edit) |edit| {
            self.result_text_model.pushStackElement();
            try self.result_text_model_diffs.applyEditRelativeToOriginal(edit, tx);
            self.result_text_model.pushStackElement();
        }

        data.handled_input1.set(true, tx, null);
        data.handled_input2.set(true, tx, null);
    }

    pub fn resetDirtyConflictsToBase(self: *Self) !void {
        const Tx = struct {
            model: *Self,
            fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                ctx.model.result_text_model.pushStackElement();
                for (ctx.model.modifiedBaseRangesMutable()) |*range| {
                    if ((try ctx.model.getState(range)).kind == .unrecognized) {
                        try ctx.model.setState(range, ModifiedBaseRangeState.base, false, false, tx);
                    }
                }
                ctx.model.result_text_model.pushStackElement();
            }
        };
        var tx_ctx = Tx{ .model = self };
        try transactionModule.transaction(self.allocator, &tx_ctx, "Reset Unknown Base Range States", Tx.run);
    }

    pub fn isHandled(self: *Self, base_range: *ModifiedBaseRange) !bool {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        return data.handledValue();
    }

    pub fn handledObservable(self: *Self, base_range: *ModifiedBaseRange) !Observable(bool) {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        return data.handled.observable();
    }

    pub fn isInputHandled(self: *Self, base_range: *ModifiedBaseRange, input_number: InputNumber) !bool {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        return if (input_number == .input1) data.handled_input1.get() else data.handled_input2.get();
    }

    pub fn inputHandledObservable(self: *Self, base_range: *ModifiedBaseRange, input_number: InputNumber) !Observable(bool) {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        return if (input_number == .input1) data.handled_input1.observable() else data.handled_input2.observable();
    }

    pub fn setInputHandled(
        self: *Self,
        base_range: *ModifiedBaseRange,
        input_number: InputNumber,
        handled: bool,
        tx: ?ITransaction,
    ) !void {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        const current = if (input_number == .input1) data.handled_input1.get() else data.handled_input2.get();
        if (current == handled) return;

        self.pushSetInputHandledUndoElement(data, input_number, handled);

        if (input_number == .input1) {
            data.handled_input1.set(handled, tx, null);
        } else {
            data.handled_input2.set(handled, tx, null);
        }
    }

    pub fn setHandled(
        self: *Self,
        base_range: *ModifiedBaseRange,
        handled: bool,
        tx: ?ITransaction,
    ) !void {
        const data = self.statesMap().get(base_range) orelse return error.BugIndicatingError;
        if (data.handledValue() == handled) return;
        data.handled_input1.set(handled, tx, null);
        data.handled_input2.set(handled, tx, null);
    }

    pub fn unhandledConflictsCount(self: *Self) usize {
        return self.unhandled_conflicts_count.observable().get();
    }

    pub fn hasUnhandledConflicts(self: *Self) bool {
        return self.has_unhandled_conflicts.observable().get();
    }

    pub fn conflictCount(self: *Self) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            if (range.isConflicting()) count += 1;
        }
        return count;
    }

    pub fn combinableConflictCount(self: *Self) !usize {
        var count: usize = 0;
        for (self.modifiedBaseRangesMutable()) |*range| {
            if (range.isConflicting() and try range.canBeCombined()) count += 1;
        }
        return count;
    }

    pub fn conflictsResolvedWithBase(self: *Self) usize {
        return self.countResolved(.base);
    }

    pub fn conflictsResolvedWithInput1(self: *Self) usize {
        return self.countResolved(.input1);
    }

    pub fn conflictsResolvedWithInput2(self: *Self) usize {
        return self.countResolved(.input2);
    }

    pub fn conflictsResolvedWithSmartCombination(self: *Self) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            const state = data.accepted.get();
            if (range.isConflicting() and state.kind == .both and state.smart_combination) count += 1;
        }
        return count;
    }

    fn countResolved(self: *Self, kind: ModifiedBaseRangeStateKind) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            if (range.isConflicting() and data.accepted.get().kind == kind) count += 1;
        }
        return count;
    }

    pub fn manuallySolvedConflictCountThatEqualNone(self: *Self) usize {
        return self.countManuallySolved(.unrecognized, false);
    }

    pub fn manuallySolvedConflictCountThatEqualSmartCombine(self: *Self) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            const accepted = data.accepted.get();
            if (range.isConflicting() and data.computed_from_diffing and
                accepted.kind == .both and accepted.smart_combination)
            {
                count += 1;
            }
        }
        return count;
    }

    fn countManuallySolved(self: *Self, kind: ModifiedBaseRangeStateKind, check_computed: bool) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            if (range.isConflicting() and data.accepted.get().kind == kind and (!check_computed or data.computed_from_diffing)) {
                count += 1;
            }
        }
        return count;
    }

    pub fn manuallySolvedConflictCountThatEqualInput1(self: *Self) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            if (range.isConflicting() and data.computed_from_diffing and data.accepted.get().kind == .input1) count += 1;
        }
        return count;
    }

    pub fn manuallySolvedConflictCountThatEqualInput2(self: *Self) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            if (range.isConflicting() and data.computed_from_diffing and data.accepted.get().kind == .input2) count += 1;
        }
        return count;
    }

    pub fn manuallySolvedConflictCountThatEqualNoneAndStartedWithBase(self: *Self) usize {
        return self.countNoneStartedWith(.base, false);
    }

    pub fn manuallySolvedConflictCountThatEqualNoneAndStartedWithInput1(self: *Self) usize {
        return self.countNoneStartedWith(.input1, false);
    }

    pub fn manuallySolvedConflictCountThatEqualNoneAndStartedWithInput2(self: *Self) usize {
        return self.countNoneStartedWith(.input2, false);
    }

    pub fn manuallySolvedConflictCountThatEqualNoneAndStartedWithBothNonSmart(self: *Self) usize {
        return self.countNoneStartedWith(.both, false);
    }

    pub fn manuallySolvedConflictCountThatEqualNoneAndStartedWithBothSmart(self: *Self) usize {
        return self.countNoneStartedWith(.both, true);
    }

    fn countNoneStartedWith(self: *Self, kind: ModifiedBaseRangeStateKind, smart: bool) usize {
        var count: usize = 0;
        for (self.modifiedBaseRanges()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            if (!range.isConflicting() or data.accepted.get().kind != .unrecognized) continue;
            const previous = data.previous_non_diffing_state orelse continue;
            if (previous.kind != kind) continue;
            if (kind == .both and previous.smart_combination != smart) continue;
            count += 1;
        }
        return count;
    }

    pub fn getInitialResultValue(self: *Self) !String {
        return String.dupe(self.allocator, self.initial_result_value.items);
    }

    pub fn getResultValueWithConflictMarkers(self: *Self) !String {
        if (self.diffComputingState() != .upToDate) {
            return error.DiffComputing;
        }
        if (self.unhandledConflictsCount() == 0) {
            return self.result_text_model.getValue(null, false);
        }

        var result_lines = try self.result_text_model.getLinesContent();
        defer {
            for (result_lines.items) |*line| line.deinit();
            result_lines.deinit(self.allocator);
        }
        var input1_lines = try self.input1.text_model.getLinesContent();
        defer {
            for (input1_lines.items) |*line| line.deinit();
            input1_lines.deinit(self.allocator);
        }
        var input2_lines = try self.input2.text_model.getLinesContent();
        defer {
            for (input2_lines.items) |*line| line.deinit();
            input2_lines.deinit(self.allocator);
        }

        var output_lines: std.ArrayList([]const u8) = .empty;
        defer output_lines.deinit(self.allocator);

        var result_start_line_number: usize = 1;
        for (self.modifiedBaseRangesMutable()) |*range| {
            const data = self.statesMap().get(range) orelse continue;
            if (data.handledValue()) continue;
            const result_range = self.result_text_model_diffs.getResultLineRange(range.base_range, null);

            try appendLinesToResult(self.allocator, &output_lines, result_lines.items, MergeEditorLineRange.fromLineNumbers(
                result_start_line_number,
                @max(result_start_line_number, result_range.startLineNumber),
            ));
            result_start_line_number = result_range.endLineNumberExclusive;

            try output_lines.append(self.allocator, "<<<<<<<");
            if (data.accepted.get().kind == .unrecognized) {
                // to prevent loss of data, use modified result as "ours"
                try appendLinesToResult(self.allocator, &output_lines, result_lines.items, result_range);
            } else {
                try appendLinesToResult(self.allocator, &output_lines, input1_lines.items, range.input1_range);
            }
            try output_lines.append(self.allocator, "=======");
            try appendLinesToResult(self.allocator, &output_lines, input2_lines.items, range.input2_range);
            try output_lines.append(self.allocator, ">>>>>>>");
        }
        try appendLinesToResult(self.allocator, &output_lines, result_lines.items, MergeEditorLineRange.fromLineNumbers(
            result_start_line_number,
            result_lines.items.len + 1,
        ));

        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(self.allocator);
        for (output_lines.items, 0..) |line, i| {
            if (i > 0) try text.append(self.allocator, '\n');
            try text.appendSlice(self.allocator, line);
        }
        return String.initOwned(self.allocator, text);
    }

    pub fn findModifiedBaseRangesInRange(
        self: *Self,
        allocator: Allocator,
        range_in_base: MergeEditorLineRange,
    ) ![]*ModifiedBaseRange {
        var result: ArrayList(*ModifiedBaseRange) = .empty;
        errdefer result.deinit(allocator);
        for (self.modifiedBaseRangesMutable()) |*range| {
            if (range.base_range.intersectsOrTouches(range_in_base)) {
                try result.append(allocator, range);
            }
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn translateInputRangeToBase(self: *Self, input: InputNumber, range_value: Range) !Range {
        const diffs = self.baseInputDiffs(input);
        var map = try self.rangeMapFromDiffs(diffs);
        defer map.deinit(self.allocator);
        var reversed = try map.reverse(self.allocator);
        defer reversed.deinit(self.allocator);
        return reversed.projectRange(range_value).output_range;
    }

    pub fn translateBaseRangeToInput(self: *Self, input: InputNumber, range_value: Range) !Range {
        const diffs = self.baseInputDiffs(input);
        var map = try self.rangeMapFromDiffs(diffs);
        defer map.deinit(self.allocator);
        return map.projectRange(range_value).output_range;
    }

    pub fn translateResultRangeToBase(self: *Self, range_value: Range) !Range {
        var map = try self.rangeMapFromDiffs(self.baseResultDiffs());
        defer map.deinit(self.allocator);
        var reversed = try map.reverse(self.allocator);
        defer reversed.deinit(self.allocator);
        return reversed.projectRange(range_value).output_range;
    }

    pub fn translateBaseRangeToResult(self: *Self, range_value: Range) !Range {
        var map = try self.rangeMapFromDiffs(self.baseResultDiffs());
        defer map.deinit(self.allocator);
        return map.projectRange(range_value).output_range;
    }

    fn rangeMapFromDiffs(self: *Self, diffs: []const DetailedLineRangeMapping) !DocumentRangeMap {
        var flattened: std.ArrayList(RangeMapping) = .empty;
        errdefer flattened.deinit(self.allocator);
        for (diffs) |diff| {
            var buffer: [1]RangeMapping = undefined;
            const range_mappings = diff.getRangeMappings(&buffer);
            try flattened.appendSlice(self.allocator, range_mappings);
        }
        return DocumentRangeMap.initOwned(try flattened.toOwnedSlice(self.allocator), 0);
    }

    pub fn setLanguageId(self: *Self, language_id: []const u8, source: ?[]const u8) !void {
        _ = source;
        if (self.language_service) |language_service| {
            const selection = try language_service.createById(language_id);
            selection.deinit();
        }
        self.base.setLanguage(language_id);
        self.input1.text_model.setLanguage(language_id);
        self.input2.text_model.setLanguage(language_id);
        self.result_text_model.setLanguage(language_id);
    }

    fn findDataById(self: *Self, id: u64) ?*ModifiedBaseRangeData {
        var iterator = self.statesMap().valueIterator();
        while (iterator.next()) |data| {
            if (data.*.id == id) return data.*;
        }
        return null;
    }

    fn applyHandledFlagsFromUndo(self: *Self, data_id: u64, input1: bool, input2: bool) void {
        if (self.isDisposed()) return;
        const data = self.findDataById(data_id) orelse return;
        data.handled_input1.set(input1, null, null);
        data.handled_input2.set(input2, null, null);
    }

    fn applyInputHandledFromUndo(self: *Self, data_id: u64, input_number: InputNumber, handled: bool) void {
        if (self.isDisposed()) return;
        const data = self.findDataById(data_id) orelse return;
        if (input_number == .input1) {
            data.handled_input1.set(handled, null, null);
        } else {
            data.handled_input2.set(handled, null, null);
        }
    }

    const MarkAsHandledUndoElement = struct {
        allocator: Allocator,
        model: *MergeEditorModel,
        data_id: u64,
        input1_handled: bool,
        input2_handled: bool,

        fn undo(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.model.applyHandledFlagsFromUndo(self.data_id, self.input1_handled, self.input2_handled);
        }

        fn redo(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.model.applyHandledFlagsFromUndo(self.data_id, true, true);
        }

        fn dispose(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const allocator = self.allocator;
            allocator.destroy(self);
        }
    };

    fn pushMarkAsHandledUndoElement(self: *Self, data: *ModifiedBaseRangeData, input1_handled: bool, input2_handled: bool) void {
        const host = self.undo_redo_service orelse return;
        const element = self.allocator.create(MarkAsHandledUndoElement) catch return;
        element.* = .{
            .allocator = self.allocator,
            .model = self,
            .data_id = data.id,
            .input1_handled = input1_handled,
            .input2_handled = input2_handled,
        };
        host.pushElement(.{
            .context = element,
            .resource = self.result_text_model.uri(),
            .code = "undoMarkAsHandled",
            .label = "Undo Mark As Handled",
            .undo_fn = MarkAsHandledUndoElement.undo,
            .redo_fn = MarkAsHandledUndoElement.redo,
            .dispose_fn = MarkAsHandledUndoElement.dispose,
        });
    }

    const SetInputHandledUndoElement = struct {
        allocator: Allocator,
        model: *MergeEditorModel,
        data_id: u64,
        input_number: InputNumber,
        handled: bool,

        fn undo(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.model.applyInputHandledFromUndo(self.data_id, self.input_number, !self.handled);
        }

        fn redo(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.model.applyInputHandledFromUndo(self.data_id, self.input_number, self.handled);
        }

        fn dispose(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const allocator = self.allocator;
            allocator.destroy(self);
        }
    };

    fn pushSetInputHandledUndoElement(self: *Self, data: *ModifiedBaseRangeData, input_number: InputNumber, handled: bool) void {
        const host = self.undo_redo_service orelse return;
        const element = self.allocator.create(SetInputHandledUndoElement) catch return;
        element.* = .{
            .allocator = self.allocator,
            .model = self,
            .data_id = data.id,
            .input_number = input_number,
            .handled = handled,
        };
        host.pushElement(.{
            .context = element,
            .resource = self.result_text_model.uri(),
            .code = "setInputHandled",
            .label = "Set Input Handled",
            .undo_fn = SetInputHandledUndoElement.undo,
            .redo_fn = SetInputHandledUndoElement.redo,
            .dispose_fn = SetInputHandledUndoElement.dispose,
        });
    }
};

fn appendLinesToResult(
    allocator: Allocator,
    result_lines: *std.ArrayList([]const u8),
    source: []const String,
    line_range: MergeEditorLineRange,
) !void {
    var i = line_range.startLineNumber;
    while (i < line_range.endLineNumberExclusive) : (i += 1) {
        if (i >= 1 and i <= source.len) {
            try result_lines.append(allocator, source[i - 1].items);
        }
    }
}

fn joinLinesWithEol(allocator: Allocator, lines: []const []const u8, eol: EOL) !String {
    const separator = if (eol == .CRLF) "\r\n" else "\n";
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (lines, 0..) |line, i| {
        if (i > 0) try text.appendSlice(allocator, separator);
        try text.appendSlice(allocator, line);
    }
    return String.initOwned(allocator, text);
}

fn lineArraysEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn compareBaseRangeAndDiff(base_range: *ModifiedBaseRange, diff: DetailedLineRangeMapping) isize {
    if (base_range.base_range.intersectsOrTouches(diff.input_range)) {
        return 0;
    }
    return MergeEditorLineRange.compareByStart(base_range.base_range, diff.input_range);
}
