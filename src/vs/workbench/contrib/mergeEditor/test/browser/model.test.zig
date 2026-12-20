// Port of `src/vs/workbench/contrib/mergeEditor/test/browser/model.test.ts`.
//
// Adaptations: there is no instantiation service/observable transaction setup.
// `ModelInterface` creates one shared language/undo/redo service set and the
// four text models (the Zig equivalent of upstream `createModelServices` +
// `createTextModel`), and calls the synchronous merge model directly.
// `await model.mergeModel.onInitialized` becomes construction completing; the
// `transaction(tx => ...)` wrapper around `setState` disappears together with
// the observable transaction parameter.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const strings = @import("../../../../../base/common/strings.zig");
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const EndOfLinePreference = @import("../../../../../editor/common/model.zig").EndOfLinePreference;
const IdentifiedSingleEditOperation = @import("../../../../../editor/common/model.zig").IdentifiedSingleEditOperation;
const String = @import("../../../../../base/common/strings.zig").String;
const LanguageService = @import("../../../../../editor/common/services/languageService.zig").LanguageService;
const LanguageConfigurationService = @import("../../../../../editor/common/languages/languageConfigurationRegistry.zig").LanguageConfigurationService;
const LanguageIdCodec = @import("../../../../../editor/common/languages.zig").LanguageIdCodec;
const UndoRedoService = @import("../../../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const TextModelCreationOptions = @import("../../../../../editor/common/model.zig").TextModelCreationOptions;
const linesDiffComputers = @import("../../../../../editor/common/diff/linesDiffComputers.zig");
const diffComputer = @import("../../browser/model/diffComputer.zig");
const IMergeDiffComputer = diffComputer.IMergeDiffComputer;
const IMergeDiffComputerResult = diffComputer.IMergeDiffComputerResult;
const toLineRange = diffComputer.toLineRange;
const toRangeMapping = diffComputer.toRangeMapping;
const mapping = @import("../../browser/model/mapping.zig");
const DetailedLineRangeMapping = mapping.DetailedLineRangeMapping;
const MergeEditorModel = @import("../../browser/model/mergeEditorModel.zig").MergeEditorModel;
const InputData = @import("../../browser/model/mergeEditorModel.zig").InputData;
const MergeEditorTelemetry = @import("../../browser/model/mergeEditorModel.zig").MergeEditorTelemetry;
const ModifiedBaseRange = @import("../../browser/model/modifiedBaseRange.zig").ModifiedBaseRange;
const ModifiedBaseRangeState = @import("../../browser/model/modifiedBaseRange.zig").ModifiedBaseRangeState;
const observable = @import("../../../../../base/common/observable.zig");
const MAX_SAFE_INTEGER = @import("../../browser/model/lineRange.zig").MAX_SAFE_INTEGER;
const InputNumber = @import("../../browser/model/modifiedBaseRange.zig").InputNumber;

const Services = struct {
    allocator: Allocator,
    codec: *LanguageIdCodec,
    language_service: *LanguageService,
    language_configuration_service: *LanguageConfigurationService,
    undo_redo_service: *UndoRedoService,
    language_id: []const u8,

    fn init(allocator: Allocator, language_id: []const u8) !Services {
        const codec = try allocator.create(LanguageIdCodec);
        errdefer allocator.destroy(codec);
        codec.* = try LanguageIdCodec.init(allocator);
        errdefer codec.deinit();
        try codec.register(language_id);

        const language_service = try allocator.create(LanguageService);
        errdefer allocator.destroy(language_service);
        language_service.* = LanguageService.init(allocator, codec);
        errdefer language_service.deinit();

        const language_configuration_service = try allocator.create(LanguageConfigurationService);
        errdefer allocator.destroy(language_configuration_service);
        language_configuration_service.* = try LanguageConfigurationService.init(allocator, language_service);
        errdefer language_configuration_service.deinit();

        const undo_redo_service = try allocator.create(UndoRedoService);
        errdefer allocator.destroy(undo_redo_service);
        undo_redo_service.* = UndoRedoService.init(allocator);
        errdefer undo_redo_service.deinit();

        return .{
            .allocator = allocator,
            .codec = codec,
            .language_service = language_service,
            .language_configuration_service = language_configuration_service,
            .undo_redo_service = undo_redo_service,
            .language_id = language_id,
        };
    }

    fn deinit(self: *Services) void {
        self.undo_redo_service.deinit();
        self.allocator.destroy(self.undo_redo_service);
        self.language_configuration_service.deinit();
        self.allocator.destroy(self.language_configuration_service);
        self.language_service.deinit();
        self.allocator.destroy(self.language_service);
        self.codec.deinit();
        self.allocator.destroy(self.codec);
    }

    /// Zig equivalent of upstream `createTextModel(text, languageId)`; options
    /// match `TestModel`/`TextModel.DEFAULT_CREATION_OPTIONS`.
    fn createTextModel(self: *Services, text: []const u8) !*TextModel {
        var reader = Io.Reader.fixed(text);
        return TextModel.init(
            self.allocator,
            std.testing.io,
            &reader,
            self.language_id,
            TextModelCreationOptions{
                .tabSize = 4,
                .indentSize = .{ .number = 4 },
                .insertSpaces = true,
                .detectIndentation = false,
                .trimAutoWhitespace = true,
                .defaultEOL = .LF,
                .isForSimpleWidget = false,
                .largeFileOptimizations = false,
                .bracketPairColorizationOptions = .{
                    .enabled = false,
                    .independentColorPoolPerBracketType = false,
                },
            },
            null,
            self.undo_redo_service,
            self.language_service,
            self.language_configuration_service,
        );
    }
};

/// Port of the inline legacy diff computer from upstream `model.test.ts`.
const TestMergeDiffComputer = struct {
    fn interface(self: *TestMergeDiffComputer) IMergeDiffComputer {
        return .{ .context = self, .compute_diff = computeDiffThunk };
    }

    fn computeDiffThunk(
        context: *anyopaque,
        allocator: Allocator,
        text_model1: *TextModel,
        text_model2: *TextModel,
    ) anyerror!IMergeDiffComputerResult {
        _ = context;
        var original_lines = try text_model1.getLinesContent();
        defer {
            for (original_lines.items) |*line| line.deinit();
            original_lines.deinit(allocator);
        }
        var modified_lines = try text_model2.getLinesContent();
        defer {
            for (modified_lines.items) |*line| line.deinit();
            modified_lines.deinit(allocator);
        }

        const all_views = try allocator.alloc([]const u8, original_lines.items.len + modified_lines.items.len);
        defer allocator.free(all_views);
        const original_views = all_views[0..original_lines.items.len];
        const modified_views = all_views[original_lines.items.len..];
        for (original_lines.items, 0..) |line, index| original_views[index] = line.items;
        for (modified_lines.items, 0..) |line, index| modified_views[index] = line.items;

        var legacy = linesDiffComputers.getLegacy();
        const computer = legacy.asLinesDiffComputer();
        var result = try computer.computeDiff(allocator, original_views, modified_views, .{
            .io = std.testing.io,
            .ignoreTrimWhitespace = false,
            .maxComputationTimeMs = 10000,
            .computeMoves = false,
        });
        defer result.deinit();

        const changes = try allocator.alloc(DetailedLineRangeMapping, result.changes.len);
        var initialized: usize = 0;
        errdefer mapping.deinitDetailedDiffs(allocator, changes[0..initialized]);
        for (result.changes, 0..) |change, i| {
            var inner: ?[]mapping.RangeMapping = null;
            if (change.inner_changes) |inner_changes| {
                const converted = try allocator.alloc(mapping.RangeMapping, inner_changes.len);
                for (inner_changes, 0..) |range_mapping, j| {
                    converted[j] = toRangeMapping(range_mapping);
                }
                inner = converted;
            }
            changes[i] = DetailedLineRangeMapping.init(
                toLineRange(change.original),
                text_model1,
                toLineRange(change.modified),
                text_model2,
                inner,
            );
            initialized += 1;
        }
        return .{ .diffs = changes };
    }
};

const MergeModelOptions = struct {
    language_id: []const u8,
    input1: []const u8,
    input2: []const u8,
    base: []const u8,
    result: []const u8,
    reset_result: bool = false,
};

const LabeledRange = struct {
    range: Range,
    label: []const u8,
};

const Projections = struct {
    base: [][]u8,
    input1: [][]u8,
    input2: [][]u8,
    result: [][]u8,

    fn deinit(self: *Projections, allocator: Allocator) void {
        freeLines(allocator, self.base);
        freeLines(allocator, self.input1);
        freeLines(allocator, self.input2);
        freeLines(allocator, self.result);
    }
};

fn freeLines(allocator: Allocator, lines: [][]u8) void {
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

const ModelInterface = struct {
    allocator: Allocator,
    services: Services,
    base_text_model: *TextModel,
    input1_text_model: *TextModel,
    input2_text_model: *TextModel,
    result_text_model: *TextModel,
    diff_computer: TestMergeDiffComputer,
    merge_model: *MergeEditorModel,

    fn init(allocator: Allocator, options: MergeModelOptions) !*ModelInterface {
        const self = try allocator.create(ModelInterface);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .services = try Services.init(allocator, options.language_id),
            .base_text_model = undefined,
            .input1_text_model = undefined,
            .input2_text_model = undefined,
            .result_text_model = undefined,
            .diff_computer = .{},
            .merge_model = undefined,
        };
        var stage: u8 = 0;
        errdefer self.deinitPartial(stage);

        self.input1_text_model = try self.services.createTextModel(options.input1);
        stage = 1;
        self.input2_text_model = try self.services.createTextModel(options.input2);
        stage = 2;
        self.base_text_model = try self.services.createTextModel(options.base);
        stage = 3;
        self.result_text_model = try self.services.createTextModel(options.result);
        stage = 4;

        self.merge_model = try MergeEditorModel.init(
            allocator,
            self.base_text_model,
            InputData{ .text_model = self.input1_text_model, .title = "", .detail = "", .description = "" },
            InputData{ .text_model = self.input2_text_model, .title = "", .detail = "", .description = "" },
            self.result_text_model,
            self.diff_computer.interface(),
            .{ .reset_result = options.reset_result },
            MergeEditorTelemetry{},
            &self.services.language_service.*,
            null,
        );
        return self;
    }

    fn deinitPartial(self: *ModelInterface, stage: u8) void {
        if (stage >= 4) {
            self.result_text_model.deinit();
            self.allocator.destroy(self.result_text_model);
        }
        if (stage >= 3) {
            self.base_text_model.deinit();
            self.allocator.destroy(self.base_text_model);
        }
        if (stage >= 2) {
            self.input2_text_model.deinit();
            self.allocator.destroy(self.input2_text_model);
        }
        if (stage >= 1) {
            self.input1_text_model.deinit();
            self.allocator.destroy(self.input1_text_model);
        }
        self.services.deinit();
    }

    fn deinit(self: *ModelInterface) void {
        self.merge_model.deinit();
        self.deinitPartial(4);
        self.allocator.destroy(self);
    }

    fn projectSide(
        self: *ModelInterface,
        source_value: []const u8,
        labeled_ranges: []const LabeledRange,
    ) ![][]u8 {
        const copy = try self.services.createTextModel(source_value);
        defer {
            copy.deinit();
            self.allocator.destroy(copy);
        }

        var operations: ArrayList(IdentifiedSingleEditOperation) = .empty;
        defer operations.deinit(self.allocator);
        var texts: ArrayList(String) = .empty;
        defer texts.deinit(self.allocator);

        for (labeled_ranges) |labeled| {
            var original = try copy.getValueInRange(labeled.range, null);
            defer original.deinit();
            const formatted = try std.fmt.allocPrint(
                self.allocator,
                "⟦{s}⟧{s}",
                .{ original.items, labeled.label },
            );
            const text = String.initOwnedSlice(self.allocator, formatted);
            try texts.append(self.allocator, text);
            try operations.append(self.allocator, IdentifiedSingleEditOperation.init(labeled.range, text));
        }
        _ = copy.applyEdits(operations.items, false) catch |err| {
            return err;
        };

        var value = try copy.getValue(.LF, false);
        defer value.deinit();
        var split = try strings.splitLines(self.allocator, value.items);
        defer split.deinit(self.allocator);

        const result = try self.allocator.alloc([]u8, split.items.len);
        var initialized: usize = 0;
        errdefer {
            for (result[0..initialized]) |line| self.allocator.free(line);
            self.allocator.free(result);
        }
        for (split.items, 0..) |line, index| {
            result[index] = try self.allocator.dupe(u8, line);
            initialized += 1;
        }
        return result;
    }

    fn getProjections(self: *ModelInterface) !Projections {
        const base_ranges = self.merge_model.modifiedBaseRangesMutable();

        var base_labels: std.ArrayList([]u8) = .empty;
        defer {
            for (base_labels.items) |label| self.allocator.free(label);
            base_labels.deinit(self.allocator);
        }
        var input1_labels: std.ArrayList([]u8) = .empty;
        defer {
            for (input1_labels.items) |label| self.allocator.free(label);
            input1_labels.deinit(self.allocator);
        }
        var input2_labels: std.ArrayList([]u8) = .empty;
        defer {
            for (input2_labels.items) |label| self.allocator.free(label);
            input2_labels.deinit(self.allocator);
        }
        var result_labels: std.ArrayList([]u8) = .empty;
        defer {
            for (result_labels.items) |label| self.allocator.free(label);
            result_labels.deinit(self.allocator);
        }

        var base_labeled: ArrayList(LabeledRange) = .empty;
        defer base_labeled.deinit(self.allocator);
        var input1_labeled: ArrayList(LabeledRange) = .empty;
        defer input1_labeled.deinit(self.allocator);
        var input2_labeled: ArrayList(LabeledRange) = .empty;
        defer input2_labeled.deinit(self.allocator);
        var result_labeled: ArrayList(LabeledRange) = .empty;
        defer result_labeled.deinit(self.allocator);

        for (base_ranges, 0..) |*base_range, index| {
            const base_label = try toSmallNumbersDec(self.allocator, index);
            try base_labels.append(self.allocator, base_label);
            try base_labeled.append(self.allocator, .{ .range = base_range.base_range.toExclusiveRange(), .label = base_label });

            const input1_label = try toSmallNumbersDec(self.allocator, index);
            try input1_labels.append(self.allocator, input1_label);
            try input1_labeled.append(self.allocator, .{ .range = base_range.input1_range.toExclusiveRange(), .label = input1_label });

            const input2_label = try toSmallNumbersDec(self.allocator, index);
            try input2_labels.append(self.allocator, input2_label);
            try input2_labeled.append(self.allocator, .{ .range = base_range.input2_range.toExclusiveRange(), .label = input2_label });

            const state = try self.merge_model.getState(base_range);
            var state_buffer: [32]u8 = undefined;
            var state_writer = Io.Writer.fixed(&state_buffer);
            try state.toString(&state_writer);
            const small_number = try toSmallNumbersDec(self.allocator, index);
            defer self.allocator.free(small_number);
            const result_label = try std.fmt.allocPrint(self.allocator, "{{{s}}}{s}", .{
                state_writer.buffered(),
                small_number,
            });
            try result_labels.append(self.allocator, result_label);
            try result_labeled.append(self.allocator, .{
                .range = self.merge_model.getLineRangeInResult(base_range.base_range).toExclusiveRange(),
                .label = result_label,
            });
        }

        var base_value = try self.merge_model.base.getValue(null, false);
        defer base_value.deinit();
        var input1_value = try self.merge_model.input1.text_model.getValue(null, false);
        defer input1_value.deinit();
        var input2_value = try self.merge_model.input2.text_model.getValue(null, false);
        defer input2_value.deinit();
        var result_value = try self.merge_model.result_text_model.getValue(null, false);
        defer result_value.deinit();

        const base_lines = try self.projectSide(base_value.items, base_labeled.items);
        errdefer freeLines(self.allocator, base_lines);
        const input1_lines = try self.projectSide(input1_value.items, input1_labeled.items);
        errdefer freeLines(self.allocator, input1_lines);
        const input2_lines = try self.projectSide(input2_value.items, input2_labeled.items);
        errdefer freeLines(self.allocator, input2_lines);
        const result_lines = try self.projectSide(result_value.items, result_labeled.items);
        return .{
            .base = base_lines,
            .input1 = input1_lines,
            .input2 = input2_lines,
            .result = result_lines,
        };
    }

    fn toggleConflict(self: *ModelInterface, conflict_index: usize, input_number: InputNumber) !void {
        if (conflict_index >= self.merge_model.modifiedBaseRanges().len) {
            return error.BugIndicatingError;
        }
        const base_range = &self.merge_model.modifiedBaseRangesMutable()[conflict_index];
        const state = try self.merge_model.getState(base_range);
        try self.merge_model.setState(base_range, state.toggle(input_number), true, false, null);
    }

    fn getResult(self: *ModelInterface) !String {
        return self.merge_model.result_text_model.getValue(null, false);
    }
};

fn toSmallNumbersDec(allocator: Allocator, value: usize) ![]u8 {
    const small_numbers = [_][]const u8{ "₀", "₁", "₂", "₃", "₄", "₅", "₆", "₇", "₈", "₉" };
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var buffer: [32]u8 = undefined;
    const digits = try std.fmt.bufPrint(&buffer, "{d}", .{value});
    for (digits) |digit| {
        try result.appendSlice(allocator, small_numbers[digit - '0']);
    }
    return result.toOwnedSlice(allocator);
}

const ExpectedProjections = struct {
    base: []const []const u8,
    input1: []const []const u8,
    input2: []const []const u8,
    result: []const []const u8,
};

fn expectLines(expected: []const []const u8, actual: [][]u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_line, actual_line| {
        try std.testing.expectEqualStrings(expected_line, actual_line);
    }
}

fn expectProjections(model: *ModelInterface, expected: ExpectedProjections) !void {
    var actual = try model.getProjections();
    defer actual.deinit(model.allocator);
    try expectLines(expected.base, actual.base);
    try expectLines(expected.input1, actual.input1);
    try expectLines(expected.input2, actual.input2);
    try expectLines(expected.result, actual.result);
}

fn expectResult(model: *ModelInterface, expected: []const u8) !void {
    var result = try model.getResult();
    defer result.deinit();
    try std.testing.expectEqualStrings(expected, result.items);
}

test "merge editor model prepend line" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "line1\nline2",
        .input1 = "0\nline1\nline2",
        .input2 = "0\nline1\nline2",
        .result = "",
    });
    defer model.deinit();

    try expectProjections(model, .{
        .base = &.{ "⟦⟧₀line1", "line2" },
        .input1 = &.{ "⟦0", "⟧₀line1", "line2" },
        .input2 = &.{ "⟦0", "⟧₀line1", "line2" },
        .result = &.{"⟦⟧{unrecognized}₀"},
    });

    try model.toggleConflict(0, .input1);
    try expectResult(model, "0\nline1\nline2");

    try model.toggleConflict(0, .input2);
    try expectResult(model, "0\n0\nline1\nline2");
}

test "merge editor model empty base" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "",
        .input1 = "input1",
        .input2 = "input2",
        .result = "",
    });
    defer model.deinit();

    try expectProjections(model, .{
        .base = &.{"⟦⟧₀"},
        .input1 = &.{"⟦input1⟧₀"},
        .input2 = &.{"⟦input2⟧₀"},
        .result = &.{"⟦⟧{base}₀"},
    });

    try model.toggleConflict(0, .input1);
    try expectResult(model, "input1");

    try model.toggleConflict(0, .input2);
    try expectResult(model, "input2");
}

test "merge editor model can merge word changes" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "hello",
        .input1 = "hallo",
        .input2 = "helloworld",
        .result = "",
    });
    defer model.deinit();

    try expectProjections(model, .{
        .base = &.{"⟦hello⟧₀"},
        .input1 = &.{"⟦hallo⟧₀"},
        .input2 = &.{"⟦helloworld⟧₀"},
        .result = &.{"⟦⟧{unrecognized}₀"},
    });

    try model.toggleConflict(0, .input1);
    try model.toggleConflict(0, .input2);
    try expectResult(model, "halloworld");
}

test "merge editor model can combine insertions at end of document" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "Zürich\nBern\nBasel\nChur\nGenf\nThun",
        .input1 = "Zürich\nBern\nChur\nDavos\nGenf\nThun\nfunction f(b:boolean) {}",
        .input2 = "Zürich\nBern\nBasel (FCB)\nChur\nGenf\nThun\nfunction f(a:number) {}",
        .result = "Zürich\nBern\nBasel\nChur\nDavos\nGenf\nThun",
    });
    defer model.deinit();

    try expectProjections(model, .{
        .base = &.{
            "Zürich",
            "Bern",
            "⟦Basel",
            "⟧₀Chur",
            "⟦⟧₁Genf",
            "Thun⟦⟧₂",
        },
        .input1 = &.{
            "Zürich",
            "Bern",
            "⟦⟧₀Chur",
            "⟦Davos",
            "⟧₁Genf",
            "Thun",
            "⟦function f(b:boolean) {}⟧₂",
        },
        .input2 = &.{
            "Zürich",
            "Bern",
            "⟦Basel (FCB)",
            "⟧₀Chur",
            "⟦⟧₁Genf",
            "Thun",
            "⟦function f(a:number) {}⟧₂",
        },
        .result = &.{
            "Zürich",
            "Bern",
            "⟦Basel",
            "⟧{base}₀Chur",
            "⟦Davos",
            "⟧{1✓}₁Genf",
            "Thun⟦⟧{base}₂",
        },
    });

    try model.toggleConflict(2, .input1);
    try model.toggleConflict(2, .input2);
    try expectResult(
        model,
        "Zürich\nBern\nBasel\nChur\nDavos\nGenf\nThun\nfunction f(b:boolean) {}\nfunction f(a:number) {}",
    );
}

test "merge editor model conflicts are reset" {
    const allocator = std.testing.allocator;
    const base_text =
        \\import { h } from 'vs/base/browser/dom';
        \\import { Disposable, IDisposable } from 'vs/base/common/lifecycle';
        \\import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';
        \\import { EditorOption } from 'vs/editor/common/config/editorOptions';
        \\import { autorun, IReader, observableFromEvent, ObservableValue } from 'vs/workbench/contrib/audioCues/browser/observable';
        \\import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';
        \\
    ;
    const input1_text =
        \\import { h } from 'vs/base/browser/dom';
        \\import { Disposable, IDisposable } from 'vs/base/common/lifecycle';
        \\import { observableSignalFromEvent } from 'vs/base/common/observable';
        \\import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';
        \\import { autorun, IReader, observableFromEvent } from 'vs/workbench/contrib/audioCues/browser/observable';
        \\import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';
        \\
    ;
    const input2_text =
        \\import { h } from 'vs/base/browser/dom';
        \\import { Disposable, IDisposable } from 'vs/base/common/lifecycle';
        \\import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';
        \\import { autorun, IReader, observableFromEvent, ObservableValue } from 'vs/workbench/contrib/audioCues/browser/observable';
        \\import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';
        \\
    ;
    const result_text = "import { h } from 'vs/base/browser/dom';\r\n" ++
        "import { Disposable, IDisposable } from 'vs/base/common/lifecycle';\r\n" ++
        "import { observableSignalFromEvent } from 'vs/base/common/observable';\r\n" ++
        "import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';\r\n" ++
        "<<<<<<< Updated upstream\r\n" ++
        "import { autorun, IReader, observableFromEvent, ObservableValue } from 'vs/workbench/contrib/audioCues/browser/observable';\r\n" ++
        "=======\r\n" ++
        "import { autorun, IReader, observableFromEvent } from 'vs/workbench/contrib/audioCues/browser/observable';\r\n" ++
        ">>>>>>> Stashed changes\r\n" ++
        "import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';\r\n";

    const model = try ModelInterface.init(allocator, .{
        .language_id = "typescript",
        .base = base_text,
        .input1 = input1_text,
        .input2 = input2_text,
        .result = result_text,
    });
    defer model.deinit();

    try expectProjections(model, .{
        .base = &.{
            "import { h } from 'vs/base/browser/dom';",
            "import { Disposable, IDisposable } from 'vs/base/common/lifecycle';",
            "⟦⟧₀import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';",
            "⟦import { EditorOption } from 'vs/editor/common/config/editorOptions';",
            "import { autorun, IReader, observableFromEvent, ObservableValue } from 'vs/workbench/contrib/audioCues/browser/observable';",
            "⟧₁import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';",
            "",
        },
        .input1 = &.{
            "import { h } from 'vs/base/browser/dom';",
            "import { Disposable, IDisposable } from 'vs/base/common/lifecycle';",
            "⟦import { observableSignalFromEvent } from 'vs/base/common/observable';",
            "⟧₀import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';",
            "⟦import { autorun, IReader, observableFromEvent } from 'vs/workbench/contrib/audioCues/browser/observable';",
            "⟧₁import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';",
            "",
        },
        .input2 = &.{
            "import { h } from 'vs/base/browser/dom';",
            "import { Disposable, IDisposable } from 'vs/base/common/lifecycle';",
            "⟦⟧₀import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';",
            "⟦import { autorun, IReader, observableFromEvent, ObservableValue } from 'vs/workbench/contrib/audioCues/browser/observable';",
            "⟧₁import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';",
            "",
        },
        .result = &.{
            "import { h } from 'vs/base/browser/dom';",
            "import { Disposable, IDisposable } from 'vs/base/common/lifecycle';",
            "⟦import { observableSignalFromEvent } from 'vs/base/common/observable';",
            "⟧{1✓}₀import { CodeEditorWidget } from 'vs/editor/browser/widget/codeEditorWidget';",
            "⟦<<<<<<< Updated upstream",
            "import { autorun, IReader, observableFromEvent, ObservableValue } from 'vs/workbench/contrib/audioCues/browser/observable';",
            "=======",
            "import { autorun, IReader, observableFromEvent } from 'vs/workbench/contrib/audioCues/browser/observable';",
            ">>>>>>> Stashed changes",
            "⟧{unrecognized}₁import { LineRange } from 'vs/workbench/contrib/mergeEditor/browser/model/lineRange';",
            "",
        },
    });
}

test "merge editor model auto-solve equal edits" {
    const allocator = std.testing.allocator;
    const base_text =
        \\const { readFileSync } = require('fs');
        \\let paths = process.argv.slice(2);
        \\main(paths);
        \\function main(paths) {
        \\    // print the welcome message
        \\    printMessage();
        \\    let data = getLineCountInfo(paths);
        \\    console.log("Lines: " + data.totalLineCount);
        \\}
        \\/**
        \\ * Prints the welcome message
        \\*/
        \\function printMessage() {
        \\    console.log("Welcome To Line Counter");
        \\}
        \\/**
        \\ * @param {string[]} paths
        \\*/
        \\function getLineCountInfo(paths) {
        \\    let lineCounts = paths.map(path => ({ path, count: getLinesLength(readFileSync(path, 'utf8')) }));
        \\    return {
        \\        totalLineCount: lineCounts.reduce((acc, { count }) => acc + count, 0),
        \\        lineCounts,
        \\    };
        \\}
        \\/**
        \\ * @param {string} str
        \\ */
        \\function getLinesLength(str) {
        \\    return str.split('\n').length;
        \\}
    ;
    const input1_text =
        \\const { readFileSync } = require('fs');
        \\let paths = process.argv.slice(2);
        \\main(paths);
        \\function main(paths) {
        \\    // print the welcome message
        \\    printMessage();
        \\    const data = getLineCountInfo(paths);
        \\    console.log("Lines: " + data.totalLineCount);
        \\}
        \\function printMessage() {
        \\    console.log("Welcome To Line Counter");
        \\}
        \\/**
        \\ * @param {string[]} paths
        \\*/
        \\function getLineCountInfo(paths) {
        \\    let lineCounts = paths.map(path => ({ path, count: getLinesLength(readFileSync(path, 'utf8')) }));
        \\    return {
        \\        totalLineCount: lineCounts.reduce((acc, { count }) => acc + count, 0),
        \\        lineCounts,
        \\    };
        \\}
        \\/**
        \\ * @param {string} str
        \\ */
        \\function getLinesLength(str) {
        \\    return str.split('\n').length;
        \\}
    ;
    const input2_text =
        \\const { readFileSync } = require('fs');
        \\let paths = process.argv.slice(2);
        \\run(paths);
        \\function run(paths) {
        \\    // print the welcome message
        \\    printMessage();
        \\    const data = getLineCountInfo(paths);
        \\    console.log("Lines: " + data.totalLineCount);
        \\}
        \\function printMessage() {
        \\    console.log("Welcome To Line Counter");
        \\}
        \\/**
        \\ * @param {string[]} paths
        \\*/
        \\function getLineCountInfo(paths) {
        \\    let lineCounts = paths.map(path => ({ path, count: getLinesLength(readFileSync(path, 'utf8')) }));
        \\    return {
        \\        totalLineCount: lineCounts.reduce((acc, { count }) => acc + count, 0),
        \\        lineCounts,
        \\    };
        \\}
        \\/**
        \\ * @param {string} str
        \\ */
        \\function getLinesLength(str) {
        \\    return str.split('\n').length;
        \\}
    ;
    const expected_result =
        \\const { readFileSync } = require('fs');
        \\let paths = process.argv.slice(2);
        \\run(paths);
        \\function run(paths) {
        \\    // print the welcome message
        \\    printMessage();
        \\    const data = getLineCountInfo(paths);
        \\    console.log("Lines: " + data.totalLineCount);
        \\}
        \\function printMessage() {
        \\    console.log("Welcome To Line Counter");
        \\}
        \\/**
        \\ * @param {string[]} paths
        \\*/
        \\function getLineCountInfo(paths) {
        \\    let lineCounts = paths.map(path => ({ path, count: getLinesLength(readFileSync(path, 'utf8')) }));
        \\    return {
        \\        totalLineCount: lineCounts.reduce((acc, { count }) => acc + count, 0),
        \\        lineCounts,
        \\    };
        \\}
        \\/**
        \\ * @param {string} str
        \\ */
        \\function getLinesLength(str) {
        \\    return str.split('\n').length;
        \\}
    ;

    const model = try ModelInterface.init(allocator, .{
        .language_id = "javascript",
        .base = base_text,
        .input1 = input1_text,
        .input2 = input2_text,
        .result = "<<<<<<< uiae\n>>>>>>> Stashed changes",
        .reset_result = true,
    });
    defer model.deinit();

    try model.merge_model.reset();
    try expectResult(model, expected_result);
}

// Additional smoke coverage for the model API that the upstream suite does not
// touch directly (counters, handled flags, translations, conflict markers).
test "merge editor model auxiliary API" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "line1\nline2",
        .input1 = "0\nline1\nline2",
        .input2 = "0\nline1\nline2",
        .result = "",
    });
    defer model.deinit();

    try std.testing.expectEqual(@as(usize, 1), model.merge_model.conflictCount());
    _ = try model.merge_model.combinableConflictCount();
    try std.testing.expectEqual(@as(usize, 1), model.merge_model.unhandledConflictsCount());
    try std.testing.expect(model.merge_model.hasUnhandledConflicts());

    var initial = try model.merge_model.getInitialResultValue();
    defer initial.deinit();
    try std.testing.expectEqualStrings("", initial.items);

    var markers = try model.merge_model.getResultValueWithConflictMarkers();
    defer markers.deinit();
    try std.testing.expect(std.mem.indexOf(u8, markers.items, "<<<<<<<") != null);
    try std.testing.expect(std.mem.indexOf(u8, markers.items, ">>>>>>>") != null);

    const base_range = &model.merge_model.modifiedBaseRangesMutable()[0];
    try model.merge_model.setInputHandled(base_range, .input1, true, null);
    try std.testing.expect(try model.merge_model.isInputHandled(base_range, .input1));
    try model.merge_model.setHandled(base_range, true, null);
    try std.testing.expect(try model.merge_model.isHandled(base_range));
    try std.testing.expectEqual(@as(usize, 0), model.merge_model.unhandledConflictsCount());

    var handled_markers = try model.merge_model.getResultValueWithConflictMarkers();
    defer handled_markers.deinit();
    try std.testing.expectEqualStrings("", handled_markers.items);

    const base_probe = Range.init(1, 1, 1, 2);
    const input_probe = try model.merge_model.translateBaseRangeToInput(.input1, base_probe);
    try std.testing.expect(input_probe.startLineNumber >= 1);
    const base_back = try model.merge_model.translateInputRangeToBase(.input1, input_probe);
    try std.testing.expect(base_back.startLineNumber >= 1);
    const result_probe = try model.merge_model.translateBaseRangeToResult(base_probe);
    try std.testing.expect(result_probe.startLineNumber >= 1);
    const result_back = try model.merge_model.translateResultRangeToBase(result_probe);
    try std.testing.expect(result_back.startLineNumber >= 1);

    const found = try model.merge_model.findModifiedBaseRangesInRange(allocator, base_range.base_range);
    defer allocator.free(found);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expect(found[0] == base_range);

    try model.merge_model.setLanguageId("plaintext", null);
    try model.merge_model.resetDirtyConflictsToBase();
    try std.testing.expectEqual(
        @import("../../browser/model/modifiedBaseRange.zig").ModifiedBaseRangeStateKind.base,
        (try model.merge_model.getState(base_range)).kind,
    );
    try expectResult(model, "line1\nline2");
}

test "merge editor model batches multiple conflict edits in one transaction" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "a\nb\nc\nd\ne\nf",
        .input1 = "A1\nb\nc\nD1\ne\nf",
        .input2 = "A2\nb\nc\nD2\ne\nf",
        .result = "",
    });
    defer model.deinit();

    var conflicts: ArrayList(*ModifiedBaseRange) = .empty;
    defer conflicts.deinit(allocator);
    for (model.merge_model.modifiedBaseRangesMutable()) |*range| {
        if (range.isConflicting()) try conflicts.append(allocator, range);
    }
    try std.testing.expectEqual(@as(usize, 2), conflicts.items.len);

    const Tx = struct {
        model: *MergeEditorModel,
        ranges: []const *ModifiedBaseRange,
        fn run(self: *@This(), tx: observable.ITransaction) anyerror!void {
            for (self.ranges) |range| {
                try self.model.setState(range, ModifiedBaseRangeState{ .kind = .input1 }, true, false, tx);
            }
        }
    };
    var tx_ctx = Tx{ .model = model.merge_model, .ranges = conflicts.items };
    try observable.transaction(allocator, &tx_ctx, "batched conflict edit", Tx.run);

    for (conflicts.items) |range| {
        try std.testing.expectEqual(
            @import("../../browser/model/modifiedBaseRange.zig").ModifiedBaseRangeStateKind.input1,
            (try model.merge_model.getState(range)).kind,
        );
        try std.testing.expect(try model.merge_model.isHandled(range));
    }
    try expectResult(model, "A1\nb\nc\nD1\ne\nf");
}

test "merge editor model preserves handled flags for result-only edits" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "a\nb",
        .input1 = "a\nb\nc",
        .input2 = "a\nb\nd",
        .result = "",
    });
    defer model.deinit();

    const conflict = &model.merge_model.modifiedBaseRangesMutable()[0];
    try model.merge_model.setState(conflict, ModifiedBaseRangeState{ .kind = .input1 }, true, false, null);
    try std.testing.expect(try model.merge_model.isHandled(conflict));

    var value = try model.result_text_model.getValue(null, false);
    defer value.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, value.items);
    try text.appendSlice(allocator, "\nextra");
    var operations = [_]IdentifiedSingleEditOperation{.init(
        Range.init(1, 1, MAX_SAFE_INTEGER, 1),
        String.initOwnedSlice(allocator, try text.toOwnedSlice(allocator)),
    )};
    _ = try model.result_text_model.pushEditOperations(null, &operations, null, null);

    // A programmatic result edit changes the accepted-state computation; the
    // regression guarded here is that the handled flag survives.
    try std.testing.expect(try model.merge_model.isHandled(conflict));
}

test "merge editor model can close while its text models stay alive" {
    const allocator = std.testing.allocator;
    const model = try ModelInterface.init(allocator, .{
        .language_id = "plaintext",
        .base = "a\nb",
        .input1 = "a\nb\nc",
        .input2 = "a\nb\nd",
        .result = "",
    });
    model.merge_model.deinit();
    var input1_value = try model.input1_text_model.getValue(null, false);
    defer input1_value.deinit();
    try std.testing.expectEqualStrings("a\nb\nc", input1_value.items);
    model.deinitPartial(4);
    allocator.destroy(model);
}

test "merge diff computer reads mergeEditor.diffAlgorithm" {
    const a = std.testing.allocator;
    const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
    const Emitter = @import("../../../../../base/common/event.zig").Emitter;
    const TestModel = @import("../../../../../editor/test/common/port/testSupport.zig").TestModel;
    const FakeConfig = struct {
        value: configuration.Value = .{ .string = "experimental" },
        changed: Emitter(configuration.Change),
        fn get(context: *anyopaque, _: []const u8) ?*const configuration.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            return &self.value;
        }
        fn interface(self: *@This()) configuration.IConfigurationService {
            return .{ .context = self, .get_value = get, .on_did_change_configuration = &self.changed };
        }
    };
    var config = FakeConfig{ .changed = .init(a) };
    defer config.changed.deinit();
    var original = try TestModel.init(a, "a\nb\nc", "plaintext");
    defer original.deinit();
    var modified = try TestModel.init(a, "a\nb\nc", "plaintext");
    defer modified.deinit();

    var computer = try diffComputer.MergeDiffComputer.initWithConfiguration(a, std.testing.io, config.interface());
    defer computer.deinit();
    try std.testing.expectEqual(diffComputer.MergeAlgorithm.experimental, computer.currentAlgorithm().?);
    config.value = .{ .string = "legacy" };
    try config.changed.fire(.{ .source = .USER, .keys = &.{"mergeEditor.diffAlgorithm"} });
    try std.testing.expectEqual(diffComputer.MergeAlgorithm.legacy, computer.currentAlgorithm().?);
    const result = try computer.computeDiff(a, original.model, modified.model);
    defer mapping.deinitDetailedDiffs(a, result.diffs.?);
    try std.testing.expectEqual(@as(usize, 0), result.diffs.?.len);
}
