// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/mergeEditorModel.ts`.
//
// Observable adaptation: the upstream model is built from `derived`,
// `autorunHandleChanges`, `transaction` and `waitForState`. That framework is
// not ported (see `docs/vscode-cli-port-plan.md` and AGENTS.md). This port keeps
// the same state transitions and recomputation order, but performs them eagerly
// when a diff list changes:
//   1. input 1/2 diff change  -> rebuild `modifiedBaseRanges` and the per-range
//      state map, then recompute accepted states from the result diff and the
//      handled flags from the accepted states (the upstream autorun's
//      `shouldRecomputeHandledFromAccepted` path).
//   2. result diff change    -> recompute accepted states from the result diff
//      only (upstream ignores handled recomputation for that change).
//   3. manual diff replacement (`removeDiffs`, `applyEditRelativeToOriginal`)
//      reports `other`, which upstream's change tracker ignores; this port
//      therefore does not notify the model for those updates.
// Since diff computation is synchronous, `onInitialized` collapses to the
// `isInitialized()` predicate; construction has completed all initial work.
//
// Service adaptations:
// - `ILanguageService` becomes an optional `*LanguageService`. The model asks it
//   for the language selection (as upstream `createById` does) and sets the
//   language id on the four text models.
// - `IUndoRedoService.pushElement` for the merge-specific resource undo elements
//   is not supported by the ported text-edit undo service. A narrow
//   `IMergeEditorUndoRedoService` host is accepted instead and may be absent in
//   headless tests (no-op).
// - `EditorModel` itself has no Zig port yet (gap recorded by the lead); a
//   minimal upstream-shaped base with the same `resolve`/`isResolved`/
//   `isDisposed`/`onWillDispose` contract lives at the top of this file.
// - `MergeEditorTelemetry` (`../telemetry.ts`) is outside the model layer. The
//   model only stores it, so this file declares an empty placeholder with the
//   upstream name until telemetry.ts is ported.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const Emitter = @import("../../../../../base/common/event.zig").Emitter;
const Position = @import("../../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const IdentifiedSingleEditOperation = @import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation;
const String = @import("../../../../../base/common/strings.zig").String;
const LanguageService = @import("../../../../../editor/common/services/languageService.zig").LanguageService;
const EOL = @import("../../../../../editor/common/core/misc/eolCounter.zig").EOL;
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
const TextModelDiffsListener = @import("./textModelDiffs.zig").TextModelDiffsListener;
const TextModelDiffState = @import("./textModelDiffs.zig").TextModelDiffState;
const modified_base_range = @import("./modifiedBaseRange.zig");
const InputNumber = modified_base_range.InputNumber;
const ModifiedBaseRange = modified_base_range.ModifiedBaseRange;
const ModifiedBaseRangeState = modified_base_range.ModifiedBaseRangeState;
const ModifiedBaseRangeStateKind = modified_base_range.ModifiedBaseRangeStateKind;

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

const ModifiedBaseRangeData = struct {
    base_range: *ModifiedBaseRange,
    accepted: ModifiedBaseRangeState = ModifiedBaseRangeState.base,
    handled_input1: bool = false,
    handled_input2: bool = false,
    computed_from_diffing: bool = false,
    previous_non_diffing_state: ?ModifiedBaseRangeState = null,
    id: u64,

    fn handled(self: *const ModifiedBaseRangeData) bool {
        return self.handled_input1 and self.handled_input2;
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

    modified_base_ranges: []ModifiedBaseRange,
    modified_base_range_result_states: std.AutoHashMap(*ModifiedBaseRange, *ModifiedBaseRangeData),

    /// Snapshot of the result text captured before initialization/reset.
    /// Upstream uses `ITextSnapshot`; the Zig text model's snapshot type is not
    /// exported yet, so the initial value is copied eagerly (same observable
    /// contract: `getInitialResultValue` returns the pre-reset text).
    initial_result_value: String,
    input1_result_mapping: DocumentLineRangeMap,
    result_input1_mapping: DocumentLineRangeMap,
    input2_result_mapping: DocumentLineRangeMap,
    result_input2_mapping: DocumentLineRangeMap,
    base_result_mapping: DocumentLineRangeMap,
    result_base_mapping: DocumentLineRangeMap,

    initialized: bool = false,
    first_run: bool = true,
    next_data_id: u64 = 1,

    const Self = @This();

    pub fn init(
        allocator: Allocator,
        base: *TextModel,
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
            .base = base,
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
            .modified_base_ranges = &.{},
            .modified_base_range_result_states = std.AutoHashMap(*ModifiedBaseRange, *ModifiedBaseRangeData).init(allocator),
            .initial_result_value = String.Empty,
            .input1_result_mapping = DocumentLineRangeMap.init(&.{}, 0),
            .result_input1_mapping = DocumentLineRangeMap.init(&.{}, 0),
            .input2_result_mapping = DocumentLineRangeMap.init(&.{}, 0),
            .result_input2_mapping = DocumentLineRangeMap.init(&.{}, 0),
            .base_result_mapping = DocumentLineRangeMap.init(&.{}, 0),
            .result_base_mapping = DocumentLineRangeMap.init(&.{}, 0),
        };
        var init_stage: u8 = 0;
        errdefer self.deinitPartial(init_stage);

        self.input1_text_model_diffs = try TextModelDiffs.init(allocator, self.base, self.input1.text_model, diff_computer);
        init_stage = 1;
        self.input2_text_model_diffs = try TextModelDiffs.init(allocator, self.base, self.input2.text_model, diff_computer);
        init_stage = 2;
        self.result_text_model_diffs = try TextModelDiffs.init(allocator, self.base, self.result_text_model, diff_computer);
        init_stage = 3;

        try self.rebuildModifiedBaseRanges();
        init_stage = 4;
        self.initial_result_value = try self.result_text_model.getValue(null, false);
        init_stage = 5;

        try self.recomputeAllMappings();

        if (self.options.reset_result) {
            try self.reset();
        }

        try self.recomputeStateFromResult(true);

        const listener = TextModelDiffsListener{
            .context = self,
            .on_did_change = onTextModelDiffsChanged,
        };
        self.input1_text_model_diffs.setListener(listener);
        self.input2_text_model_diffs.setListener(listener);
        self.result_text_model_diffs.setListener(listener);

        self.initialized = true;
        return self;
    }

    /// Releases children after a partial constructor failure. The public
    /// `deinit` also reports the model to the undo/redo host.
    fn deinitPartial(self: *Self, init_stage: u8) void {
        if (init_stage >= 3) self.result_text_model_diffs.deinit();
        if (init_stage >= 2) self.input2_text_model_diffs.deinit();
        if (init_stage >= 1) self.input1_text_model_diffs.deinit();
        self.freeModifiedBaseRanges();
        self.input1_result_mapping.deinit(self.allocator);
        self.result_input1_mapping.deinit(self.allocator);
        self.input2_result_mapping.deinit(self.allocator);
        self.result_input2_mapping.deinit(self.allocator);
        self.base_result_mapping.deinit(self.allocator);
        self.result_base_mapping.deinit(self.allocator);
        if (init_stage >= 5) self.initial_result_value.deinit();
        self.editor_model.deinit();
    }

    /// Upstream `EditorModel.dispose` hook. Full ownership teardown is `deinit`
    /// because Zig object allocation is explicit.
    pub fn dispose(self: *Self) void {
        self.editor_model.dispose();
    }

    pub fn deinit(self: *Self) void {
        if (self.undo_redo_service) |service| service.removeModelElements(self);
        self.editor_model.dispose();
        self.input1_text_model_diffs.deinit();
        self.input2_text_model_diffs.deinit();
        self.result_text_model_diffs.deinit();
        self.freeModifiedBaseRanges();
        self.input1_result_mapping.deinit(self.allocator);
        self.result_input1_mapping.deinit(self.allocator);
        self.input2_result_mapping.deinit(self.allocator);
        self.result_input2_mapping.deinit(self.allocator);
        self.base_result_mapping.deinit(self.allocator);
        self.result_base_mapping.deinit(self.allocator);
        self.initial_result_value.deinit();
        self.editor_model.deinit();
        self.allocator.destroy(self);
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

    fn freeModifiedBaseRanges(self: *Self) void {
        var iterator = self.modified_base_range_result_states.valueIterator();
        while (iterator.next()) |data| self.allocator.destroy(data.*);
        self.modified_base_range_result_states.deinit();
        self.modified_base_range_result_states = std.AutoHashMap(*ModifiedBaseRange, *ModifiedBaseRangeData).init(self.allocator);
        ModifiedBaseRange.freeRanges(self.allocator, self.modified_base_ranges);
        self.modified_base_ranges = &.{};
    }

    fn rebuildModifiedBaseRanges(self: *Self) !void {
        var iterator = self.modified_base_range_result_states.valueIterator();
        while (iterator.next()) |data| self.allocator.destroy(data.*);
        self.modified_base_range_result_states.clearRetainingCapacity();
        ModifiedBaseRange.freeRanges(self.allocator, self.modified_base_ranges);
        self.modified_base_ranges = &.{};

        const ranges = try ModifiedBaseRange.fromDiffs(
            self.allocator,
            self.input1_text_model_diffs.diffs(),
            self.input2_text_model_diffs.diffs(),
            self.base,
            self.input1.text_model,
            self.input2.text_model,
        );
        self.modified_base_ranges = ranges;
        errdefer self.freeModifiedBaseRanges();

        try self.modified_base_range_result_states.ensureTotalCapacity(@intCast(ranges.len));
        for (ranges) |*range| {
            const data = try self.allocator.create(ModifiedBaseRangeData);
            data.* = .{
                .base_range = range,
                .id = self.next_data_id,
            };
            self.next_data_id += 1;
            self.modified_base_range_result_states.putAssumeCapacity(range, data);
        }
    }

    fn baseInputDiffs(self: *Self, input_number: InputNumber) []const DetailedLineRangeMapping {
        return if (input_number == .input1)
            self.input1_text_model_diffs.diffs()
        else
            self.input2_text_model_diffs.diffs();
    }

    pub fn baseInput1Diffs(self: *Self) []const DetailedLineRangeMapping {
        return self.input1_text_model_diffs.diffs();
    }

    pub fn baseInput2Diffs(self: *Self) []const DetailedLineRangeMapping {
        return self.input2_text_model_diffs.diffs();
    }

    pub fn baseResultDiffs(self: *Self) []const DetailedLineRangeMapping {
        return self.result_text_model_diffs.diffs();
    }

    pub fn modifiedBaseRanges(self: *const Self) []const ModifiedBaseRange {
        return self.modified_base_ranges;
    }

    pub fn isApplyingEditInResult(self: *Self) bool {
        return self.result_text_model_diffs.isApplyingChange();
    }

    pub fn getLineRangeInResult(self: *Self, base_range: MergeEditorLineRange) MergeEditorLineRange {
        return self.result_text_model_diffs.getResultLineRange(base_range);
    }

    pub fn diffComputingState(self: *Self) MergeEditorModelState {
        const states = [_]TextModelDiffState{
            self.input1_text_model_diffs.state(),
            self.input2_text_model_diffs.state(),
            self.result_text_model_diffs.state(),
        };
        return combineDiffComputingState(&states);
    }

    pub fn inputDiffComputingState(self: *Self) MergeEditorModelState {
        const states = [_]TextModelDiffState{
            self.input1_text_model_diffs.state(),
            self.input2_text_model_diffs.state(),
        };
        return combineDiffComputingState(&states);
    }

    pub fn isUpToDate(self: *Self) bool {
        return self.diffComputingState() == .upToDate;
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

    fn onTextModelDiffsChanged(
        context: *anyopaque,
        changed_diffs: *TextModelDiffs,
        reason: TextModelDiffChangeReason,
    ) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (!self.initialized) return;
        if (reason == .other) {
            // Manual `_diffs` replacement (upstream observables with reason
            // `other`): derived mappings recompute on read; accepted state and
            // handled flags are intentionally left untouched.
            try self.recomputeAllMappings();
            return;
        }

        if (changed_diffs == self.input1_text_model_diffs or
            changed_diffs == self.input2_text_model_diffs)
        {
            // Upstream `modifiedBaseRanges` is derived from both input diff
            // observables, so an input change rebuilds the range list and its
            // fresh state map, then the autorun restores accepted/handled state
            // from the result diffs.
            try self.rebuildModifiedBaseRanges();
            try self.recomputeAllMappings();
            try self.recomputeStateFromResult(true);
        } else {
            // Result-only changes keep the state map (and handled flags) and
            // only recompute accepted states from the new result diff.
            try self.recomputeMappingsForResult();
            try self.recomputeStateFromResult(false);
        }
    }

    fn recomputeAllMappings(self: *Self) !void {
        try self.recomputeMappingsForInput(.input1);
        try self.recomputeMappingsForInput(.input2);
        try self.recomputeMappingsForResult();
    }

    fn recomputeMappingsForInput(self: *Self, input_number: InputNumber) !void {
        const input_diffs = self.baseInputDiffs(input_number);
        const input_line_count = if (input_number == .input1)
            self.input1.text_model.getLineCount()
        else
            self.input2.text_model.getLineCount();
        var map = try self.getInputResultMapping(input_diffs, self.result_text_model_diffs.diffs(), input_line_count);
        errdefer map.deinit(self.allocator);
        var reverse = try map.reverse(self.allocator);
        errdefer reverse.deinit(self.allocator);

        const target = if (input_number == .input1) &self.input1_result_mapping else &self.input2_result_mapping;
        const target_reverse = if (input_number == .input1) &self.result_input1_mapping else &self.result_input2_mapping;
        target.deinit(self.allocator);
        target.* = map;
        target_reverse.deinit(self.allocator);
        target_reverse.* = reverse;
    }

    fn recomputeMappingsForResult(self: *Self) !void {
        var map = try self.getBaseResultMapping(self.result_text_model_diffs.diffs());
        errdefer map.deinit(self.allocator);
        const reverse = try map.reverse(self.allocator);
        self.base_result_mapping.deinit(self.allocator);
        self.base_result_mapping = map;
        self.result_base_mapping.deinit(self.allocator);
        self.result_base_mapping = reverse;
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

    fn updateBaseRangeAcceptedState(self: *Self, result_diffs: []const DetailedLineRangeMapping) !void {
        var right_index: usize = 0;
        for (self.modified_base_ranges) |*base_range| {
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

            const data = self.modified_base_range_result_states.get(base_range) orelse continue;
            const new_state = try self.computeState(base_range, touching);
            const old_state = data.accepted;
            if (!old_state.equals(new_state)) {
                if (!self.first_run and !data.computed_from_diffing) {
                    // Don't set this on the first run - the first run might be
                    // used to restore state.
                    data.computed_from_diffing = true;
                    data.previous_non_diffing_state = old_state;
                }
                data.accepted = new_state;
            }
        }
        self.first_run = false;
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
                const result_range = self.result_text_model_diffs.getResultLineRange(base_range.base_range);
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

    fn recomputeStateFromResult(self: *Self, should_recompute_handled_from_accepted: bool) !void {
        if (!self.isUpToDate()) return;
        try self.updateBaseRangeAcceptedState(self.result_text_model_diffs.diffs());
        if (should_recompute_handled_from_accepted) {
            for (self.modified_base_ranges) |*range| {
                const data = self.modified_base_range_result_states.get(range) orelse continue;
                const state = data.accepted;
                const handled = !(state.kind == .base or state.kind == .unrecognized);
                data.handled_input1 = handled;
                data.handled_input2 = handled;
            }
        }
    }

    fn computeAutoMergedResult(self: *Self) !String {
        var base_lines = try self.base.getLinesContent();
        defer {
            for (base_lines.items) |*line| line.deinit();
            base_lines.deinit();
        }
        var input1_lines = try self.input1.text_model.getLinesContent();
        defer {
            for (input1_lines.items) |*line| line.deinit();
            input1_lines.deinit();
        }
        var input2_lines = try self.input2.text_model.getLinesContent();
        defer {
            for (input2_lines.items) |*line| line.deinit();
            input2_lines.deinit();
        }

        var result_lines = ArrayList([]const u8).init(self.allocator);
        defer result_lines.deinit();

        var base_start_line_number: usize = 1;
        for (self.modified_base_ranges) |base_range| {
            try appendLinesToResult(&result_lines, base_lines.items, MergeEditorLineRange.fromLineNumbers(
                base_start_line_number,
                base_range.base_range.startLineNumber,
            ));
            base_start_line_number = base_range.base_range.endLineNumberExclusive;

            if (base_range.input1_diffs.len == 0) {
                try appendLinesToResult(&result_lines, input2_lines.items, base_range.input2_range);
            } else if (base_range.input2_diffs.len == 0) {
                try appendLinesToResult(&result_lines, input1_lines.items, base_range.input1_range);
            } else if (base_range.is_equal_change) {
                try appendLinesToResult(&result_lines, input1_lines.items, base_range.input1_range);
            } else {
                try appendLinesToResult(&result_lines, base_lines.items, base_range.base_range);
            }
        }
        try appendLinesToResult(&result_lines, base_lines.items, MergeEditorLineRange.fromLineNumbers(
            base_start_line_number,
            base_lines.items.len + 1,
        ));

        return joinLinesWithEol(self.allocator, result_lines.items, self.result_text_model.getEOL());
    }

    pub fn reset(self: *Self) !void {
        if (self.inputDiffComputingState() != .upToDate) {
            return error.DiffComputing;
        }

        for (self.modified_base_ranges) |*range| {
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

            const data = self.modified_base_range_result_states.get(range) orelse continue;
            data.accepted = new_state;
            data.computed_from_diffing = false;
            data.previous_non_diffing_state = null;
            data.handled_input1 = handled;
            data.handled_input2 = handled;
        }

        const auto_merged = try self.computeAutoMergedResult();
        // `pushEditOperations` takes ownership of the replacement text.
        var operations = [_]IdentifiedSingleEditOperation{.init(
            Range.init(1, 1, MAX_SAFE_INTEGER, 1),
            auto_merged,
        )};
        _ = try self.result_text_model.pushEditOperations(null, &operations, null, null);
    }

    pub fn hasBaseRange(self: *Self, base_range: *ModifiedBaseRange) bool {
        return self.modified_base_range_result_states.contains(base_range);
    }

    pub fn getState(self: *Self, base_range: *ModifiedBaseRange) !ModifiedBaseRangeState {
        const data = self.modified_base_range_result_states.get(base_range) orelse return error.BugIndicatingError;
        return data.accepted;
    }

    pub fn setState(
        self: *Self,
        base_range: *ModifiedBaseRange,
        state: ModifiedBaseRangeState,
        mark_input_as_handled: bool,
        push_stack_element: bool,
    ) !void {
        _ = mark_input_as_handled;
        _ = push_stack_element;
        if (!self.isUpToDate()) return error.BugIndicatingError;

        const data = self.modified_base_range_result_states.get(base_range) orelse return error.BugIndicatingError;

        const conflicting_diffs = try self.result_text_model_diffs.findTouchingDiffs(base_range.base_range);
        defer self.allocator.free(conflicting_diffs);
        try self.result_text_model_diffs.removeDiffs(conflicting_diffs);

        const edit_result = try base_range.getEditForBase(state);
        defer if (edit_result.edit) |edit| edit.deinit(self.allocator);

        data.accepted = edit_result.effective_state;
        data.previous_non_diffing_state = null;
        data.computed_from_diffing = false;

        const input1_handled = data.handled_input1;
        const input2_handled = data.handled_input2;
        if (!input1_handled or !input2_handled) {
            self.pushMarkAsHandledUndoElement(data, input1_handled, input2_handled);
        }

        if (edit_result.edit) |edit| {
            self.result_text_model.pushStackElement();
            try self.result_text_model_diffs.applyEditRelativeToOriginal(edit);
            self.result_text_model.pushStackElement();
        }

        data.handled_input1 = true;
        data.handled_input2 = true;
    }

    pub fn resetDirtyConflictsToBase(self: *Self) !void {
        self.result_text_model.pushStackElement();
        for (self.modified_base_ranges) |*range| {
            if ((try self.getState(range)).kind == .unrecognized) {
                try self.setState(range, ModifiedBaseRangeState.base, false, false);
            }
        }
        self.result_text_model.pushStackElement();
    }

    pub fn isHandled(self: *Self, base_range: *ModifiedBaseRange) !bool {
        const data = self.modified_base_range_result_states.get(base_range) orelse return error.BugIndicatingError;
        return data.handled();
    }

    pub fn isInputHandled(self: *Self, base_range: *ModifiedBaseRange, input_number: InputNumber) !bool {
        const data = self.modified_base_range_result_states.get(base_range) orelse return error.BugIndicatingError;
        return if (input_number == .input1) data.handled_input1 else data.handled_input2;
    }

    pub fn setInputHandled(
        self: *Self,
        base_range: *ModifiedBaseRange,
        input_number: InputNumber,
        handled: bool,
    ) !void {
        const data = self.modified_base_range_result_states.get(base_range) orelse return error.BugIndicatingError;
        const current = if (input_number == .input1) data.handled_input1 else data.handled_input2;
        if (current == handled) return;

        self.pushSetInputHandledUndoElement(data, input_number, handled);

        if (input_number == .input1) {
            data.handled_input1 = handled;
        } else {
            data.handled_input2 = handled;
        }
    }

    pub fn setHandled(self: *Self, base_range: *ModifiedBaseRange, handled: bool) !void {
        const data = self.modified_base_range_result_states.get(base_range) orelse return error.BugIndicatingError;
        if (data.handled() == handled) return;
        data.handled_input1 = handled;
        data.handled_input2 = handled;
    }

    fn findDataById(self: *Self, id: u64) ?*ModifiedBaseRangeData {
        var iterator = self.modified_base_range_result_states.valueIterator();
        while (iterator.next()) |data| {
            if (data.*.id == id) return data.*;
        }
        return null;
    }

    fn applyHandledFlagsFromUndo(self: *Self, data_id: u64, input1: bool, input2: bool) void {
        if (self.isDisposed()) return;
        const data = self.findDataById(data_id) orelse return;
        data.handled_input1 = input1;
        data.handled_input2 = input2;
    }

    fn applyInputHandledFromUndo(self: *Self, data_id: u64, input_number: InputNumber, handled: bool) void {
        if (self.isDisposed()) return;
        const data = self.findDataById(data_id) orelse return;
        if (input_number == .input1) {
            data.handled_input1 = handled;
        } else {
            data.handled_input2 = handled;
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
            result_lines.deinit();
        }
        var input1_lines = try self.input1.text_model.getLinesContent();
        defer {
            for (input1_lines.items) |*line| line.deinit();
            input1_lines.deinit();
        }
        var input2_lines = try self.input2.text_model.getLinesContent();
        defer {
            for (input2_lines.items) |*line| line.deinit();
            input2_lines.deinit();
        }

        var output_lines = ArrayList([]const u8).init(self.allocator);
        defer output_lines.deinit();

        var result_start_line_number: usize = 1;
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (data.handled()) continue;
            const result_range = self.result_text_model_diffs.getResultLineRange(range.base_range);

            try appendLinesToResult(&output_lines, result_lines.items, MergeEditorLineRange.fromLineNumbers(
                result_start_line_number,
                @max(result_start_line_number, result_range.startLineNumber),
            ));
            result_start_line_number = result_range.endLineNumberExclusive;

            try output_lines.append("<<<<<<<");
            if (data.accepted.kind == .unrecognized) {
                // to prevent loss of data, use modified result as "ours"
                try appendLinesToResult(&output_lines, result_lines.items, result_range);
            } else {
                try appendLinesToResult(&output_lines, input1_lines.items, range.input1_range);
            }
            try output_lines.append("=======");
            try appendLinesToResult(&output_lines, input2_lines.items, range.input2_range);
            try output_lines.append(">>>>>>>");
        }
        try appendLinesToResult(&output_lines, result_lines.items, MergeEditorLineRange.fromLineNumbers(
            result_start_line_number,
            result_lines.items.len + 1,
        ));

        var text = ArrayList(u8).init(self.allocator);
        errdefer text.deinit();
        for (output_lines.items, 0..) |line, i| {
            if (i > 0) try text.append('\n');
            try text.appendSlice(line);
        }
        return String.initOwned(text);
    }

    pub fn conflictCount(self: *Self) usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
            if (range.isConflicting()) count += 1;
        }
        return count;
    }

    pub fn combinableConflictCount(self: *Self) !usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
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
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            const state = data.accepted;
            if (range.isConflicting() and state.kind == .both and state.smart_combination) count += 1;
        }
        return count;
    }

    fn countResolved(self: *Self, kind: ModifiedBaseRangeStateKind) usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (range.isConflicting() and data.accepted.kind == kind) count += 1;
        }
        return count;
    }

    pub fn manuallySolvedConflictCountThatEqualNone(self: *Self) usize {
        return self.countManuallySolved(.unrecognized, false);
    }

    pub fn manuallySolvedConflictCountThatEqualSmartCombine(self: *Self) usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (range.isConflicting() and data.computed_from_diffing and
                data.accepted.kind == .both and data.accepted.smart_combination)
            {
                count += 1;
            }
        }
        return count;
    }

    fn countManuallySolved(self: *Self, kind: ModifiedBaseRangeStateKind, check_computed: bool) usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (range.isConflicting() and data.accepted.kind == kind and (!check_computed or data.computed_from_diffing)) {
                count += 1;
            }
        }
        return count;
    }

    pub fn manuallySolvedConflictCountThatEqualInput1(self: *Self) usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (range.isConflicting() and data.computed_from_diffing and data.accepted.kind == .input1) count += 1;
        }
        return count;
    }

    pub fn manuallySolvedConflictCountThatEqualInput2(self: *Self) usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (range.isConflicting() and data.computed_from_diffing and data.accepted.kind == .input2) count += 1;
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
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (!range.isConflicting() or data.accepted.kind != .unrecognized) continue;
            const previous = data.previous_non_diffing_state orelse continue;
            if (previous.kind != kind) continue;
            if (kind == .both and previous.smart_combination != smart) continue;
            count += 1;
        }
        return count;
    }

    pub fn unhandledConflictsCount(self: *Self) usize {
        var count: usize = 0;
        for (self.modified_base_ranges) |*range| {
            const data = self.modified_base_range_result_states.get(range) orelse continue;
            if (!data.handled()) count += 1;
        }
        return count;
    }

    pub fn hasUnhandledConflicts(self: *Self) bool {
        return self.unhandledConflictsCount() > 0;
    }

    pub fn findModifiedBaseRangesInRange(
        self: *Self,
        allocator: Allocator,
        range_in_base: MergeEditorLineRange,
    ) ![]*ModifiedBaseRange {
        var result = ArrayList(*ModifiedBaseRange).init(allocator);
        errdefer result.deinit();
        for (self.modified_base_ranges) |*range| {
            if (range.base_range.intersectsOrTouches(range_in_base)) {
                try result.append(range);
            }
        }
        return result.toOwnedSlice();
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
        var map = try self.rangeMapFromDiffs(self.result_text_model_diffs.diffs());
        defer map.deinit(self.allocator);
        var reversed = try map.reverse(self.allocator);
        defer reversed.deinit(self.allocator);
        return reversed.projectRange(range_value).output_range;
    }

    pub fn translateBaseRangeToResult(self: *Self, range_value: Range) !Range {
        var map = try self.rangeMapFromDiffs(self.result_text_model_diffs.diffs());
        defer map.deinit(self.allocator);
        return map.projectRange(range_value).output_range;
    }

    fn rangeMapFromDiffs(self: *Self, diffs: []const DetailedLineRangeMapping) !DocumentRangeMap {
        var flattened = ArrayList(RangeMapping).init(self.allocator);
        errdefer flattened.deinit();
        for (diffs) |diff| {
            var buffer: [1]RangeMapping = undefined;
            const range_mappings = diff.getRangeMappings(&buffer);
            try flattened.appendSlice(range_mappings);
        }
        return DocumentRangeMap.initOwned(try flattened.toOwnedSlice(), 0);
    }
};

fn appendLinesToResult(
    result_lines: *ArrayList([]const u8),
    source: []const String,
    line_range: MergeEditorLineRange,
) !void {
    var i = line_range.startLineNumber;
    while (i < line_range.endLineNumberExclusive) : (i += 1) {
        if (i >= 1 and i <= source.len) {
            try result_lines.append(source[i - 1].items);
        }
    }
}

fn joinLinesWithEol(allocator: Allocator, lines: []const []const u8, eol: EOL) !String {
    const separator = if (eol == .CRLF) "\r\n" else "\n";
    var text = ArrayList(u8).init(allocator);
    errdefer text.deinit();
    for (lines, 0..) |line, i| {
        if (i > 0) try text.appendSlice(separator);
        try text.appendSlice(line);
    }
    return String.initOwned(text);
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
