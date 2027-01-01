// Reduced port of `src/vs/editor/common/viewModel/viewModelLines.ts` for a
// terminal editor.
//
// The browser class also manages view zones, line heights, decorations and
// view events. The TUI has none of those, so this port keeps the
// wrapping/mapping core:
//   * one projection per model line
//   * a constant-time prefix sum of view line counts
//   * view <-> model position/range conversion
//   * incremental model line changed/inserted/deleted updates
//   * an `ICursorSimpleModel` view over wrapped view lines
//   * the guide queries (`getViewLinesIndentGuides`,
//     `getViewLinesBracketGuides`, `getActiveIndentGuide`), including the
//     wrapped-line blocking/filtering rules

const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const ArrayQueue = @import("../../../base/common/arrays.zig").ArrayQueue;

const strings = @import("../../../base/common/strings.zig");
const Position = @import("../core/position.zig").Position;
const Range = @import("../core/range.zig").Range;
const PositionAffinity = @import("../model.zig").PositionAffinity;
const TextModel = @import("../model/textModel.zig").TextModel;
const ConstantTimePrefixSumComputer = @import("../model/prefixSumComputer.zig").ConstantTimePrefixSumComputer;
const ViewLineData = @import("../viewModel.zig").ViewLineData;
const LineTokens = @import("../tokens/lineTokens.zig").LineTokens;
const ICursorSimpleModel = @import("../cursorCommon.zig").ICursorSimpleModel;
const ICoordinatesConverter = @import("../coordinatesConverter.zig").ICoordinatesConverter;
const ModelLineProjection = @import("./modelLineProjection.zig").ModelLineProjection;
const ModelDecorationOptions = @import("../model.zig").ModelDecorationOptions;
const ModelDecoration = @import("../model.zig").ModelDecoration;
const ModelDeltaDecoration = @import("../model.zig").ModelDeltaDecoration;
const inline_mod = @import("./inlineDecorations.zig");
const InlineDecoration = inline_mod.InlineDecoration;
const ModelLineProjectionData = @import("../modelLineProjectionData.zig").ModelLineProjectionData;
const WordBreak = @import("../modelLineProjectionData.zig").WordBreak;
const LineInjectedText = @import("../textModelEvents.zig").LineInjectedText;
const ModelRawContentChangedEvent = @import("../textModelEvents.zig").ModelRawContentChangedEvent;
const WrappingIndent = @import("../config/editorOptions.zig").WrappingIndent;
const monospace = @import("./monospaceLineBreaksComputer.zig");
const text_model_guides = @import("../textModelGuides.zig");
const IndentGuide = text_model_guides.IndentGuide;
const IndentGuideHorizontalLine = text_model_guides.IndentGuideHorizontalLine;
const LineGuides = text_model_guides.LineGuides;
const BracketGuideOptions = text_model_guides.BracketGuideOptions;
const IActiveIndentGuideInfo = text_model_guides.IActiveIndentGuideInfo;

const WrappingCharacterClassifier = monospace.WrappingCharacterClassifier;

/// Upstream `IndentGuideRepeatOption`: how a wrapped model line repeats the
/// indent-guide count across its view lines.
const IndentGuideRepeatOption = enum { block_none, block_subsequent, block_all };

pub const ViewLineInfo = struct {
    model_line: usize,
    output_index: usize,
};

pub const ProjectedViewModelLines = struct {
    allocator: Allocator,
    model: *TextModel,
    editor_id: usize,
    /// Upstream `ViewModelImpl` (`USE_IDENTITY_LINES_COLLECTION &&
    /// model.isTooLargeForTokenization()`): uses a 1:1 identity view over the
    /// model (`ViewModelLinesFromModelAsIs`) with no projections or prefix sum.
    identity: bool = false,
    classifier: WrappingCharacterClassifier,
    projections: std.ArrayList(ModelLineProjection),
    prefix: ConstantTimePrefixSumComputer,
    wrapping_column: usize,
    tab_size: usize,
    wrapping_indent: WrappingIndent,
    word_break: WordBreak,
    /// Model line ranges hidden by folding. The projections carry the actual
    /// visibility flag; this list is the normalized source used to rebuild it.
    hidden_ranges: std.ArrayList(Range),
    /// Tracked decorations mirroring upstream `_hiddenAreasDecorationIds`; the
    /// model adjusts them across edits so a fold stays on its content.
    hidden_decoration_ids: []u64 = &.{},
    hidden_options: ModelDecorationOptions = ModelDecorationOptions.init("hidden-area", .NeverGrowsWhenTypingAtEdges),
    /// Diagnostic counter: how many times the whole projection list was
    /// rebuilt. Incremental edit mapping must not bump this on a normal edit.
    rebuild_all_count: usize = 0,

    // Scratch storage used by the cursor interface and the renderer. Data
    // returned by `getLineContent`/`getViewLineData` is borrowed until the next
    // call of the same method.
    cursor_line_content: std.ArrayList(u8),
    view_line_content: std.ArrayList(u8),
    view_line_tokens: ?LineTokens,
    viewport_render_active: bool = false,
    viewport_tokens_model_line: usize = 0,
    view_line_inline_decorations: std.ArrayList(InlineDecoration),

    pub fn init(
        allocator: Allocator,
        model: *TextModel,
        wrapping_column: usize,
        tab_size: usize,
        wrapping_indent: WrappingIndent,
        word_break: WordBreak,
    ) !ProjectedViewModelLines {
        return initForEditor(allocator, 0, model, wrapping_column, tab_size, wrapping_indent, word_break);
    }

    pub fn initForEditor(
        allocator: Allocator,
        editor_id: usize,
        model: *TextModel,
        wrapping_column: usize,
        tab_size: usize,
        wrapping_indent: WrappingIndent,
        word_break: WordBreak,
    ) !ProjectedViewModelLines {
        var classifier = try WrappingCharacterClassifier.init(
            allocator,
            monospace.default_break_before_characters,
            monospace.default_break_after_characters,
        );
        var classifier_owned = true;
        defer if (classifier_owned) classifier.deinit();

        var projections: std.ArrayList(ModelLineProjection) = .empty;
        var projections_owned = true;
        defer if (projections_owned) projections.deinit(allocator);

        var prefix = try ConstantTimePrefixSumComputer.init(allocator, &.{});
        var prefix_owned = true;
        defer if (prefix_owned) prefix.deinit();

        var result = ProjectedViewModelLines{
            .allocator = allocator,
            .model = model,
            .editor_id = editor_id,
            .identity = model.isTooLargeForTokenization(),
            .classifier = classifier,
            .projections = projections,
            .prefix = prefix,
            .wrapping_column = wrapping_column,
            .tab_size = @max(tab_size, 1),
            .wrapping_indent = wrapping_indent,
            .word_break = word_break,
            .hidden_ranges = .empty,
            .cursor_line_content = .empty,
            .view_line_content = .empty,
            .view_line_tokens = null,
            .view_line_inline_decorations = .empty,
        };
        classifier_owned = false;
        projections_owned = false;
        prefix_owned = false;
        errdefer result.deinit();
        if (!result.identity) try result.rebuildAll();
        return result;
    }

    pub fn isStale(self: *const ProjectedViewModelLines, model_line_count: usize) bool {
        if (self.identity) return false;
        return self.projections.items.len != model_line_count;
    }

    pub fn deinit(self: *ProjectedViewModelLines) void {
        // ViewModelLinesFromProjectedModel.dispose: the model can outlive
        // this view, and each hidden decoration borrows its hidden_options.
        if (self.hidden_decoration_ids.len != 0) {
            const allocator = self.model.getAllocator();
            const removed = self.model.deltaDecorations(self.hidden_decoration_ids, &.{}, 0) catch &.{};
            allocator.free(removed);
            allocator.free(self.hidden_decoration_ids);
            self.hidden_decoration_ids = &.{};
        }
        for (self.projections.items) |*projection| projection.deinit();
        self.projections.deinit(self.allocator);
        self.prefix.deinit();
        self.hidden_ranges.deinit(self.allocator);
        self.classifier.deinit();
        self.cursor_line_content.deinit(self.allocator);
        self.view_line_content.deinit(self.allocator);
        self.view_line_inline_decorations.deinit(self.allocator);
        if (self.view_line_tokens) |*tokens| tokens.deinit();
        self.view_line_tokens = null;
    }

    fn computeProjectionForLine(self: *ProjectedViewModelLines, line_number: usize) !ModelLineProjection {
        const injected = try self.model.getLineInjectedText(line_number, self.editor_id);
        defer self.model.getAllocator().free(injected);
        return self.computeProjection(line_number, null, injected);
    }

    fn computeProjection(self: *ProjectedViewModelLines, line_number: usize, previous: ?ModelLineProjectionData, injected: []const LineInjectedText) !ModelLineProjection {
        if (injected.len == 0 and self.wrapping_column == 0) {
            var projection = ModelLineProjection.init(self.allocator, null);
            projection.visible = !self.isModelLineHidden(line_number);
            return projection;
        }
        const line = try self.model.getLineContent(line_number);
        defer line.deinit();
        const data = if (injected.len > 0)
            try monospace.computeLineBreaksWithInjections(self.allocator, &self.classifier, line.items, injected, self.tab_size, self.wrapping_column, self.wrapping_indent, self.word_break)
        else
            try monospace.computeLineBreaksWithPrevious(
                previous,
                self.allocator,
                &self.classifier,
                line.items,
                self.tab_size,
                self.wrapping_column,
                self.wrapping_indent,
                self.word_break,
            );
        var projection = ModelLineProjection.init(self.allocator, data);
        projection.visible = !self.isModelLineHidden(line_number);
        return projection;
    }

    /// First model line hidden by the current hidden ranges, in O(ranges).
    pub fn isModelLineHidden(self: *const ProjectedViewModelLines, line_number: usize) bool {
        if (self.identity) return false;
        for (self.hidden_ranges.items) |range| {
            if (line_number < range.startLineNumber) return false;
            if (line_number <= range.endLineNumber) return true;
        }
        return false;
    }

    pub fn getHiddenAreas(self: *const ProjectedViewModelLines) []const Range {
        if (self.identity) return &.{};
        return self.hidden_ranges.items;
    }

    pub fn isModelLineVisible(self: *const ProjectedViewModelLines, line_number: usize) bool {
        if (self.identity) return line_number >= 1 and line_number <= self.model.getLineCount();
        if (line_number < 1 or line_number > self.projections.items.len) return false;
        return self.projections.items[line_number - 1].isVisible();
    }

    /// Replaces the hidden model-line ranges. Returns whether the line mapping
    /// changed. Port of `ViewModelLinesFromProjectedModel.setHiddenAreas`: the
    /// ranges are validated and normalized, then every affected projection is
    /// toggled and the prefix sum updated. If every line would be hidden the
    /// ranges are dropped again, as upstream does.
    pub fn setHiddenAreas(self: *ProjectedViewModelLines, ranges: []const Range) !bool {
        if (self.identity) return false;
        var validated: std.ArrayList(Range) = .empty;
        defer validated.deinit(self.allocator);
        for (ranges) |range| {
            if (range.startLineNumber == 0 or range.endLineNumber == 0) continue;
            try validated.append(self.allocator, self.model.validateRange(range));
        }
        const normalized = try normalizeLineRanges(self.allocator, validated.items);
        defer self.allocator.free(normalized);

        if (rangesEqual(self.hidden_ranges.items, normalized)) return false;

        const allocator = self.model.getAllocator();
        var decorations = try allocator.alloc(ModelDeltaDecoration, normalized.len);
        defer allocator.free(decorations);
        for (normalized, 0..) |range, index| decorations[index] = .{ .range = range, .options = &self.hidden_options };
        const ids = try self.model.deltaDecorations(self.hidden_decoration_ids, decorations, 0);
        allocator.free(self.hidden_decoration_ids);
        self.hidden_decoration_ids = ids;

        try self.refreshHiddenRanges();
        var has_visible = false;
        for (self.projections.items, 0..) |*projection, index| {
            const hidden = self.isModelLineHidden(index + 1);
            if (projection.isVisible() == hidden) {
                projection.setVisible(!hidden);
                self.prefix.setValue(index, projection.getViewLineCount());
            }
            if (!hidden) has_visible = true;
        }
        if (!has_visible) {
            // Cannot have everything hidden; reveal everything.
            _ = try self.setHiddenAreas(&.{});
        }
        return true;
    }

    pub fn rebuildAll(self: *ProjectedViewModelLines) !void {
        if (self.identity) return;
        try self.constructLines(false);
    }

    fn constructLines(self: *ProjectedViewModelLines, only_wrapping_column_changed: bool) !void {
        self.rebuild_all_count += 1;
        var new_projections: std.ArrayList(ModelLineProjection) = .empty;
        var projections_owned = true;
        defer if (projections_owned) {
            for (new_projections.items) |*projection| projection.deinit();
            new_projections.deinit(self.allocator);
        };

        var counts: std.ArrayList(usize) = .empty;
        defer counts.deinit(self.allocator);

        const line_count = self.model.getLineCount();
        try new_projections.ensureTotalCapacityPrecise(self.allocator, line_count);
        try counts.ensureTotalCapacityPrecise(self.allocator, line_count);
        const decorations = try self.model.getInjectedTextDecorations(0);
        defer self.model.getAllocator().free(decorations);
        var injected = try LineInjectedText.fromDecorations(self.allocator, ModelDecoration.forEditor(decorations, self.editor_id));
        defer injected.deinit(self.allocator);
        var injection_index: usize = 0;
        var line_number: usize = 1;
        while (line_number <= line_count) : (line_number += 1) {
            const previous = if (only_wrapping_column_changed) self.projections.items[line_number - 1].data else null;
            const start = injection_index;
            while (injection_index < injected.items.len and injected.items[injection_index].lineNumber == line_number) : (injection_index += 1) {}
            var projection = try self.computeProjection(line_number, previous, injected.items[start..injection_index]);
            const view_line_count = projection.getViewLineCount();
            new_projections.append(self.allocator, projection) catch |err| {
                projection.deinit();
                return err;
            };
            try counts.append(self.allocator, view_line_count);
        }

        const new_prefix = try ConstantTimePrefixSumComputer.init(self.allocator, counts.items);

        for (self.projections.items) |*projection| projection.deinit();
        self.projections.deinit(self.allocator);
        self.projections = new_projections;
        projections_owned = false;
        self.prefix.deinit();
        self.prefix = new_prefix;
    }

    pub fn setWrappingColumn(self: *ProjectedViewModelLines, column: usize) !bool {
        return self.setWrappingOptions(column, self.wrapping_indent);
    }

    /// Updates the wrapping column (0 means no soft wrap) and continuation
    /// indentation together. Rebuilds only when either value changes.
    pub fn setWrappingOptions(self: *ProjectedViewModelLines, column: usize, indent: WrappingIndent) !bool {
        if (self.identity) return false;
        if (self.wrapping_column == column and self.wrapping_indent == indent) return false;
        const old_column = self.wrapping_column;
        const old_indent = self.wrapping_indent;
        self.wrapping_column = column;
        self.wrapping_indent = indent;
        errdefer {
            self.wrapping_column = old_column;
            self.wrapping_indent = old_indent;
        }
        try self.constructLines(old_indent == indent);
        return true;
    }

    pub fn setTabSize(self: *ProjectedViewModelLines, tab_size: usize) !bool {
        if (self.identity) return false;
        const new_tab_size = @max(tab_size, 1);
        if (self.tab_size == new_tab_size) return false;
        self.tab_size = new_tab_size;
        try self.rebuildAll();
        return true;
    }

    pub fn applyRawChanges(self: *ProjectedViewModelLines, event: *const ModelRawContentChangedEvent) !void {
        if (self.identity) return;
        // ViewModelImpl.onDidChangeContentOrInjectedText computes all line
        // breaks against the final buffer, then splices at the original line
        // numbers in change order. A move can make those two numbers differ.
        var projections: ArrayList(ModelLineProjection) = .empty;
        defer projections.deinit(self.allocator);
        var consumed: usize = 0;
        defer for (projections.items[consumed..]) |*projection| projection.deinit();
        for (event.changes.items) |change| {
            switch (change) {
                .linesInserted => |inserted| {
                    try projections.ensureUnusedCapacity(self.allocator, inserted.count);
                    for (0..inserted.count) |i| {
                        projections.appendAssumeCapacity(try self.computeProjectionForLine(inserted.fromLineNumberPostEdit + i));
                    }
                },
                .lineChanged => |changed| {
                    try projections.ensureUnusedCapacity(self.allocator, 1);
                    projections.appendAssumeCapacity(try self.computeProjectionForLine(changed.lineNumberPostEdit));
                },
                else => {},
            }
        }

        var queue = ArrayQueue(ModelLineProjection).init(projections.items);
        for (event.changes.items) |change| {
            switch (change) {
                .flush => {
                    try self.refreshHiddenRanges();
                    try self.rebuildAll();
                    return;
                },
                .linesDeleted => |deleted| self.removeLines(deleted.fromLineNumber, deleted.toLineNumber),
                .linesInserted => |inserted| {
                    try self.insertLines(inserted.fromLineNumber, queue.takeCount(inserted.count));
                    consumed += inserted.count;
                },
                .lineChanged => |changed| {
                    self.onModelLineChanged(changed.lineNumber, queue.dequeue().?);
                    consumed += 1;
                },
                .eolChanged => {},
            }
        }
        // Decorations already tracked the edit; re-read the ranges and bring
        // every inserted/replaced projection in line with the new visibility.
        try self.refreshHiddenRanges();
        for (self.projections.items, 0..) |*projection, index| {
            const hidden = self.isModelLineHidden(index + 1);
            if (projection.isVisible() == hidden) {
                projection.setVisible(!hidden);
                self.prefix.setValue(index, projection.getViewLineCount());
            }
        }
    }

    fn refreshHiddenRanges(self: *ProjectedViewModelLines) !void {
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.allocator);
        for (self.hidden_decoration_ids) |id| {
            const range = self.model.getDecorationRange(id) orelse continue;
            try ranges.append(self.allocator, range);
        }
        self.hidden_ranges.clearRetainingCapacity();
        if (ranges.items.len > 0) {
            const normalized = try normalizeLineRanges(self.allocator, ranges.items);
            defer self.allocator.free(normalized);
            try self.hidden_ranges.appendSlice(self.allocator, normalized);
        }
    }

    fn removeLines(self: *ProjectedViewModelLines, from_line: usize, to_line: usize) void {
        const start_index = from_line - 1;
        const count = to_line - from_line + 1;
        for (self.projections.items[start_index .. start_index + count]) |*projection| {
            projection.deinit();
        }
        const tail_start = start_index + count;
        if (tail_start < self.projections.items.len) {
            std.mem.copyForwards(
                ModelLineProjection,
                self.projections.items[start_index .. self.projections.items.len - count],
                self.projections.items[tail_start..],
            );
        }
        self.projections.shrinkRetainingCapacity(self.projections.items.len - count);
        self.prefix.removeValues(start_index, count);
    }

    fn insertLines(self: *ProjectedViewModelLines, from_line: usize, projections: []const ModelLineProjection) !void {
        const index = from_line - 1;
        const counts = try self.allocator.alloc(usize, projections.len);
        defer self.allocator.free(counts);
        for (projections, counts) |*projection, *count| count.* = projection.getViewLineCount();
        try self.projections.ensureUnusedCapacity(self.allocator, projections.len);
        try self.prefix.insertValues(index, counts);
        self.projections.insertSliceAssumeCapacity(index, projections);
    }

    pub fn replaceLine(self: *ProjectedViewModelLines, line_number: usize) !void {
        if (self.identity) return;
        self.onModelLineChanged(line_number, try self.computeProjectionForLine(line_number));
    }

    fn onModelLineChanged(self: *ProjectedViewModelLines, line_number: usize, projection: ModelLineProjection) void {
        const index = line_number - 1;
        const visible = self.projections.items[index].isVisible();
        self.projections.items[index].deinit();
        self.projections.items[index] = projection;
        self.projections.items[index].setVisible(visible);
        self.prefix.setValue(index, self.projections.items[index].getViewLineCount());
    }

    pub fn getViewLineCount(self: *ProjectedViewModelLines) usize {
        if (self.identity) return self.model.getLineCount();
        return self.prefix.getTotalSum();
    }

    /// Number of full projection rebuilds; diagnostics for tests/benchmarks.
    pub fn rebuildAllCount(self: *const ProjectedViewModelLines) usize {
        return self.rebuild_all_count;
    }

    fn toValidViewLineNumber(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        if (view_line_number < 1) return 1;
        const count = self.getViewLineCount();
        if (count == 0) return 1;
        if (view_line_number > count) return count;
        return view_line_number;
    }

    pub fn getViewLineInfo(self: *ProjectedViewModelLines, view_line_number: usize) ViewLineInfo {
        const view_line = self.toValidViewLineNumber(view_line_number);
        if (self.identity) return .{ .model_line = view_line, .output_index = 0 };
        const result = self.prefix.getIndexOf(view_line - 1);
        return .{ .model_line = result.index + 1, .output_index = result.remainder };
    }

    pub fn getModelLineNumber(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        return self.getViewLineInfo(view_line_number).model_line;
    }

    pub fn getOutputLineIndex(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        return self.getViewLineInfo(view_line_number).output_index;
    }

    /// Maps a column in the view line's output content to the model column.
    /// `view_column` is one-based and counts the wrapped line's indentation.
    pub fn getModelColumnOfViewPosition(
        self: *ProjectedViewModelLines,
        view_line_number: usize,
        view_column: usize,
    ) usize {
        if (self.identity) return view_column;
        const info = self.getViewLineInfo(view_line_number);
        return self.projections.items[info.model_line - 1].getModelColumnOfViewPosition(
            info.output_index,
            view_column,
        );
    }

    pub fn getModelLineViewLineCount(self: *ProjectedViewModelLines, model_line_number: usize) usize {
        if (self.identity) return 1;
        if (model_line_number < 1 or model_line_number > self.projections.items.len) return 1;
        return self.projections.items[model_line_number - 1].getViewLineCount();
    }

    pub fn getViewLineNumber(self: *ProjectedViewModelLines, model_line_number: usize, output_index: usize) usize {
        if (self.identity) return model_line_number;
        return self.prefix.getPrefixSum(model_line_number - 1) + output_index + 1;
    }

    pub fn getViewLineNumberOfModelPosition(self: *ProjectedViewModelLines, model_line_number: usize, model_column: usize) usize {
        if (self.identity) return self.toValidViewLineNumber(model_line_number);
        if (model_line_number < 1 or model_line_number > self.projections.items.len) return 1;
        const delta = 1 + self.prefix.getPrefixSum(model_line_number - 1);
        return self.projections.items[model_line_number - 1].getViewLineNumberOfModelPosition(delta, model_column);
    }

    pub fn beginViewportRender(self: *ProjectedViewModelLines) void {
        self.viewport_render_active = true;
        self.viewport_tokens_model_line = 0;
    }

    pub fn endViewportRender(self: *ProjectedViewModelLines) void {
        self.viewport_render_active = false;
        self.viewport_tokens_model_line = 0;
    }

    pub fn getViewLineData(self: *ProjectedViewModelLines, view_line_number: usize) !ViewLineData {
        if (self.identity) {
            const line_number = self.toValidViewLineNumber(view_line_number);
            if (self.view_line_tokens) |*old| {
                old.deinit();
                self.view_line_tokens = null;
            }
            self.view_line_tokens = try self.model.tokenization().getLineTokens(line_number);
            const stored = &self.view_line_tokens.?;
            self.view_line_content.clearRetainingCapacity();
            try self.view_line_content.appendSlice(self.allocator, stored.getLineContent());
            return ViewLineData.init(
                self.view_line_content.items,
                false,
                1,
                self.view_line_content.items.len + 1,
                0,
                @import("../tokens/lineTokens.zig").IViewLineTokens.init(stored),
                null,
            );
        }
        const info = self.getViewLineInfo(view_line_number);
        const reuse = self.viewport_render_active and self.viewport_tokens_model_line == info.model_line and self.view_line_tokens != null;
        var result = try self.projections.items[info.model_line - 1].getViewLineDataCached(
            self.model,
            info.model_line,
            info.output_index,
            &self.view_line_tokens,
            &self.view_line_content,
            reuse,
        );
        self.viewport_tokens_model_line = if (self.viewport_render_active) info.model_line else 0;
        self.view_line_inline_decorations.clearRetainingCapacity();
        if (self.projections.items[info.model_line - 1].data) |data| {
            if (data.injectionOffsets != null) {
                var computer = inline_mod.InjectedTextInlineDecorationsComputer.init(self.allocator, .{
                    .context = self,
                    .getInjectionOptions = InjectionContext.getOptions,
                    .getInjectionOffsets = InjectionContext.getOffsets,
                    .getBreakOffsets = InjectionContext.getBreaks,
                    .getWrappedTextIndentLength = InjectionContext.getIndent,
                    .getBaseViewLineNumber = InjectionContext.getBaseLine,
                });
                var decorations = try computer.getInlineDecorations(info.model_line);
                defer decorations.deinit();
                try self.view_line_inline_decorations.appendSlice(self.allocator, decorations.lines[info.output_index]);
                result.inlineDecorations = self.view_line_inline_decorations.items;
            }
        }
        return result;
    }

    const InjectionContext = struct {
        fn lines(context: *anyopaque) *ProjectedViewModelLines {
            return @ptrCast(@alignCast(context));
        }
        fn data(context: *anyopaque, line: usize) ModelLineProjectionData {
            return lines(context).projections.items[line - 1].data.?;
        }
        fn getOptions(context: *anyopaque, line: usize) ?[]const @import("../model.zig").InjectedTextOptions {
            return data(context, line).injectionOptions;
        }
        fn getOffsets(context: *anyopaque, line: usize) ?[]const usize {
            return data(context, line).injectionOffsets;
        }
        fn getBreaks(context: *anyopaque, line: usize) []const usize {
            return data(context, line).breakOffsets;
        }
        fn getIndent(context: *anyopaque, line: usize) usize {
            return data(context, line).wrappedTextIndentLength;
        }
        fn getBaseLine(context: *anyopaque, line: usize) usize {
            return lines(context).getViewLineNumber(line, 0);
        }
    };

    pub fn getLineContent(self: *ProjectedViewModelLines, view_line_number: usize) []const u8 {
        if (self.identity) {
            const line_number = self.toValidViewLineNumber(view_line_number);
            self.cursor_line_content.clearRetainingCapacity();
            const line = self.model.getLineContent(line_number) catch return "";
            defer line.deinit();
            self.cursor_line_content.appendSlice(self.allocator, line.items) catch return "";
            return self.cursor_line_content.items;
        }
        const info = self.getViewLineInfo(view_line_number);
        self.projections.items[info.model_line - 1].fillViewLineContent(
            self.allocator,
            self.model,
            info.model_line,
            info.output_index,
            &self.cursor_line_content,
        ) catch return "";
        return self.cursor_line_content.items;
    }

    pub fn getLineCount(self: *ProjectedViewModelLines) usize {
        return self.getViewLineCount();
    }

    pub fn getLineLength(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        if (self.identity) return self.model.getLineLength(self.toValidViewLineNumber(view_line_number));
        const info = self.getViewLineInfo(view_line_number);
        return self.projections.items[info.model_line - 1].getViewLineLength(self.model, info.model_line, info.output_index);
    }

    pub fn getViewLineContinuesWithWrappedLine(self: *ProjectedViewModelLines, view_line_number: usize) bool {
        if (self.identity) return false;
        const info = self.getViewLineInfo(view_line_number);
        return self.projections.items[info.model_line - 1].getViewLineContinuesWithWrappedLine(info.output_index);
    }

    pub fn getLineMinColumn(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        if (self.identity) return self.model.getLineMinColumn(self.toValidViewLineNumber(view_line_number));
        const info = self.getViewLineInfo(view_line_number);
        return self.projections.items[info.model_line - 1].getViewLineMinColumn(self.model, info.model_line, info.output_index);
    }

    pub fn getLineMaxColumn(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        if (self.identity) return self.model.getLineMaxColumn(self.toValidViewLineNumber(view_line_number));
        const info = self.getViewLineInfo(view_line_number);
        return self.projections.items[info.model_line - 1].getViewLineMaxColumn(self.model, info.model_line, info.output_index);
    }

    pub fn getLineFirstNonWhitespaceColumn(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        const content = self.getLineContent(view_line_number);
        const index = strings.firstNonWhitespaceIndex(content) orelse return 0;
        return index + 1;
    }

    pub fn getLineLastNonWhitespaceColumn(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        const content = self.getLineContent(view_line_number);
        const index = strings.lastNonWhitespaceIndex(content) orelse return 0;
        return index + 2;
    }

    pub fn getLineIndentColumn(self: *ProjectedViewModelLines, view_line_number: usize) usize {
        return self.getLineFirstNonWhitespaceColumn(view_line_number);
    }

    // #region Guides (upstream `ViewModelLines` guide queries)

    const ViewLineInfoGroupedByModelRange = struct {
        model_range: Range,
        view_lines: []ViewLineInfo,
    };

    fn getMaxColumnOfViewLine(self: *ProjectedViewModelLines, info: ViewLineInfo) usize {
        return self.projections.items[info.model_line - 1].getViewLineMaxColumn(
            self.model,
            info.model_line,
            info.output_index,
        );
    }

    fn getModelStartPositionOfViewLine(self: *ProjectedViewModelLines, info: ViewLineInfo) Position {
        const projection = &self.projections.items[info.model_line - 1];
        const min_view_column = projection.getViewLineMinColumn(
            self.model,
            info.model_line,
            info.output_index,
        );
        const column = projection.getModelColumnOfViewPosition(info.output_index, min_view_column);
        return Position.init(info.model_line, column);
    }

    fn getModelEndPositionOfViewLine(self: *ProjectedViewModelLines, info: ViewLineInfo) Position {
        const projection = &self.projections.items[info.model_line - 1];
        const max_view_column = projection.getViewLineMaxColumn(
            self.model,
            info.model_line,
            info.output_index,
        );
        const column = projection.getModelColumnOfViewPosition(info.output_index, max_view_column);
        return Position.init(info.model_line, column);
    }

    pub fn getInjectedTextAt(self: *ProjectedViewModelLines, view_line: usize, view_column: usize) ?@import("../modelLineProjectionData.zig").InjectedText {
        if (self.identity) return null;
        const info = self.getViewLineInfo(view_line);
        return self.projections.items[info.model_line - 1].getInjectedTextAt(info.output_index, view_column);
    }

    /// Upstream `convertViewPositionToModelPosition` for one position.
    pub fn convertViewPositionToModelPosition(
        self: *ProjectedViewModelLines,
        view_line_number: usize,
        view_column: usize,
    ) Position {
        if (self.identity) return self.model.validatePosition(Position.init(view_line_number, view_column));
        const info = self.getViewLineInfo(view_line_number);
        const projection = &self.projections.items[info.model_line - 1];
        const column = projection.getModelColumnOfViewPosition(info.output_index, view_column);
        return Position.init(info.model_line, column);
    }

    /// Upstream `convertModelPositionToViewPosition` for one position.
    pub fn convertModelPositionToViewPosition(
        self: *ProjectedViewModelLines,
        model_line_number: usize,
        model_column: usize,
        affinity: PositionAffinity,
    ) Position {
        if (self.identity) return self.model.validatePosition(Position.init(model_line_number, model_column));
        const projection = &self.projections.items[model_line_number - 1];
        const delta = 1 + self.prefix.getPrefixSum(model_line_number - 1);
        return projection.getViewPositionOfModelPosition(delta, model_column, affinity);
    }

    /// Upstream `ViewModelLines.getViewLineInfosGroupedByModelRanges`: groups
    /// consecutive visible view lines that share a contiguous model range,
    /// flushing a group when a hidden model line is crossed. The returned slice
    /// and each `view_lines` slice are owned by the caller.
    fn getViewLineInfosGroupedByModelRanges(
        self: *ProjectedViewModelLines,
        allocator: Allocator,
        view_start_line_number: usize,
        view_end_line_number: usize,
    ) ![]ViewLineInfoGroupedByModelRange {
        const start_view_line = self.getViewLineInfo(view_start_line_number);
        const end_view_line = self.getViewLineInfo(view_end_line_number);

        var result: ArrayList(ViewLineInfoGroupedByModelRange) = .empty;
        errdefer {
            for (result.items) |group| allocator.free(group.view_lines);
            result.deinit(allocator);
        }
        var view_lines: ArrayList(ViewLineInfo) = .empty;
        var view_lines_owned = true;
        defer if (view_lines_owned) view_lines.deinit(allocator);

        var last_visible_model_pos: ?Position = self.getModelStartPositionOfViewLine(start_view_line);

        var cur_model_line = start_view_line.model_line;
        while (cur_model_line <= end_view_line.model_line) : (cur_model_line += 1) {
            const line = &self.projections.items[cur_model_line - 1];

            if (line.isVisible()) {
                const start_offset = if (cur_model_line == start_view_line.model_line)
                    start_view_line.output_index
                else
                    0;
                const end_offset = if (cur_model_line == end_view_line.model_line)
                    end_view_line.output_index + 1
                else
                    line.getViewLineCount();
                var i = start_offset;
                while (i < end_offset) : (i += 1) {
                    try view_lines.append(allocator, .{ .model_line = cur_model_line, .output_index = i });
                }
            }

            if (!line.isVisible() and last_visible_model_pos != null) {
                const last_visible_model_pos_2 = Position.init(
                    cur_model_line - 1,
                    self.model.getLineMaxColumn(cur_model_line - 1) + 1,
                );
                {
                    const group_view_lines = try view_lines.toOwnedSlice(allocator);
                    errdefer allocator.free(group_view_lines);
                    try result.append(allocator, .{
                        .model_range = Range.fromPositions(last_visible_model_pos.?, last_visible_model_pos_2),
                        .view_lines = group_view_lines,
                    });
                }
                view_lines = .empty;
                last_visible_model_pos = null;
            } else if (line.isVisible() and last_visible_model_pos == null) {
                last_visible_model_pos = Position.init(cur_model_line, 1);
            }
        }

        if (last_visible_model_pos != null) {
            {
                const group_view_lines = try view_lines.toOwnedSlice(allocator);
                errdefer allocator.free(group_view_lines);
                try result.append(allocator, .{
                    .model_range = Range.fromPositions(
                        last_visible_model_pos.?,
                        self.getModelEndPositionOfViewLine(end_view_line),
                    ),
                    .view_lines = group_view_lines,
                });
            }
        } else {
            view_lines.deinit(allocator);
            view_lines_owned = false;
        }

        view_lines_owned = false;
        return result.toOwnedSlice(allocator);
    }

    /// Upstream `ViewModelLines.getViewLinesBracketGuides`. Guides are queried
    /// per model range and projected onto the requested view lines, filtering
    /// guides that belong to a different wrapped line.
    pub fn getViewLinesBracketGuides(
        self: *ProjectedViewModelLines,
        allocator: Allocator,
        view_start_line_number: usize,
        view_end_line_number: usize,
        active_view_position: ?Position,
        options: BracketGuideOptions,
    ) ![]LineGuides {
        const start_line_number = self.toValidViewLineNumber(view_start_line_number);
        const end_line_number = self.toValidViewLineNumber(view_end_line_number);
        if (end_line_number < start_line_number) return error.IllegalValueForEndLineNumber;
        const result = try allocator.alloc(LineGuides, end_line_number - start_line_number + 1);
        var initialized: usize = 0;
        errdefer {
            for (result[0..initialized]) |*guides| guides.deinit(allocator);
            allocator.free(result);
        }
        for (result) |*guides| {
            guides.* = .empty;
            initialized += 1;
        }
        if (self.identity) return result;

        const model_active_position: ?Position = if (active_view_position) |position|
            self.convertViewPositionToModelPosition(position.lineNumber, position.column)
        else
            null;

        const groups = try self.getViewLineInfosGroupedByModelRanges(
            allocator,
            start_line_number,
            end_line_number,
        );
        defer {
            for (groups) |group| allocator.free(group.view_lines);
            allocator.free(groups);
        }

        for (groups) |group| {
            const model_range_start_line_number = group.model_range.startLineNumber;
            const bracket_guides_per_model_line = try self.model.guides().getLinesBracketGuides(
                allocator,
                model_range_start_line_number,
                group.model_range.endLineNumber,
                model_active_position,
                options,
            );
            defer {
                for (bracket_guides_per_model_line) |*line| line.deinit(allocator);
                allocator.free(bracket_guides_per_model_line);
            }

            for (group.view_lines) |view_line_info| {
                const bracket_guides = bracket_guides_per_model_line[
                    view_line_info.model_line - model_range_start_line_number
                ].items;
                const projection = &self.projections.items[view_line_info.model_line - 1];
                const view_line_number = self.getViewLineNumber(
                    view_line_info.model_line,
                    view_line_info.output_index,
                );
                if (view_line_number < start_line_number or view_line_number > end_line_number) continue;
                const output = &result[view_line_number - start_line_number];

                for (bracket_guides) |guide| {
                    if (guide.forWrappedLinesAfterColumn != -1) {
                        const position = projection.getViewPositionOfModelPosition(
                            0,
                            @intCast(guide.forWrappedLinesAfterColumn),
                            .None,
                        );
                        if (position.lineNumber >= view_line_info.output_index) continue;
                    }
                    if (guide.forWrappedLinesBeforeOrAtColumn != -1) {
                        const position = projection.getViewPositionOfModelPosition(
                            0,
                            @intCast(guide.forWrappedLinesBeforeOrAtColumn),
                            .None,
                        );
                        if (position.lineNumber < view_line_info.output_index) continue;
                    }

                    if (guide.horizontalLine == null) {
                        try output.append(allocator, cloneGuide(guide));
                        continue;
                    }

                    var column: isize = -1;
                    if (guide.column != -1) {
                        const position = projection.getViewPositionOfModelPosition(
                            0,
                            @intCast(guide.column),
                            .None,
                        );
                        if (position.lineNumber == view_line_info.output_index) {
                            column = @intCast(position.column);
                        } else if (position.lineNumber < view_line_info.output_index) {
                            column = @intCast(projection.getViewLineMinColumn(
                                self.model,
                                view_line_info.model_line,
                                view_line_info.output_index,
                            ));
                        } else {
                            continue;
                        }
                    }

                    const view_position = self.convertModelPositionToViewPosition(
                        view_line_info.model_line,
                        guide.horizontalLine.?.endColumn,
                        .None,
                    );
                    const end_position = projection.getViewPositionOfModelPosition(
                        0,
                        guide.horizontalLine.?.endColumn,
                        .None,
                    );
                    if (end_position.lineNumber == view_line_info.output_index) {
                        try output.append(allocator, .{
                            .visibleColumn = guide.visibleColumn,
                            .column = column,
                            .className = guide.className,
                            .horizontalLine = .{
                                .top = guide.horizontalLine.?.top,
                                .endColumn = view_position.column,
                            },
                            .forWrappedLinesAfterColumn = -1,
                            .forWrappedLinesBeforeOrAtColumn = -1,
                        });
                    } else if (end_position.lineNumber < view_line_info.output_index) {
                        continue;
                    } else {
                        if (guide.visibleColumn != -1) continue;
                        try output.append(allocator, .{
                            .visibleColumn = guide.visibleColumn,
                            .column = column,
                            .className = guide.className,
                            .horizontalLine = .{
                                .top = guide.horizontalLine.?.top,
                                .endColumn = self.getMaxColumnOfViewLine(view_line_info),
                            },
                            .forWrappedLinesAfterColumn = -1,
                            .forWrappedLinesBeforeOrAtColumn = -1,
                        });
                    }
                }
            }
        }

        return result;
    }

    /// Upstream `ViewModelLines.getViewLinesIndentGuides`: queries the model
    /// once per run of visible lines and repeats each count across the model
    /// line's wrapped view lines, blocking repeated guides as upstream does.
    pub fn getViewLinesIndentGuides(
        self: *ProjectedViewModelLines,
        allocator: Allocator,
        view_start_line_number: usize,
        view_end_line_number: usize,
    ) ![]usize {
        const start_line_number = self.toValidViewLineNumber(view_start_line_number);
        const end_line_number = self.toValidViewLineNumber(view_end_line_number);
        if (end_line_number < start_line_number) return error.IllegalValueForEndLineNumber;
        if (self.identity) {
            const view_indents = try allocator.alloc(usize, end_line_number - start_line_number + 1);
            @memset(view_indents, 0);
            return view_indents;
        }

        const model_start = self.convertViewPositionToModelPosition(
            start_line_number,
            self.getLineMinColumn(start_line_number),
        );
        const model_end = self.convertViewPositionToModelPosition(
            end_line_number,
            self.getLineMaxColumn(end_line_number),
        );

        var result: std.ArrayList(usize) = .empty;
        defer result.deinit(allocator);
        var result_repeat_count: std.ArrayList(usize) = .empty;
        defer result_repeat_count.deinit(allocator);
        var result_repeat_option: ArrayList(IndentGuideRepeatOption) = .empty;
        defer result_repeat_option.deinit(allocator);

        const model_start_line_index = model_start.lineNumber - 1;
        const model_end_line_index = model_end.lineNumber - 1;

        var request_start: ?usize = null;
        var model_line_index = model_start_line_index;
        while (model_line_index <= model_end_line_index) : (model_line_index += 1) {
            const line = &self.projections.items[model_line_index];
            if (line.isVisible()) {
                const view_line_start_index = line.getViewLineNumberOfModelPosition(
                    0,
                    if (model_line_index == model_start_line_index) model_start.column else 1,
                );
                const view_line_end_index = line.getViewLineNumberOfModelPosition(
                    0,
                    self.model.getLineMaxColumn(model_line_index + 1),
                );
                const count = view_line_end_index - view_line_start_index + 1;
                var option: IndentGuideRepeatOption = .block_none;
                if (count > 1 and line.getViewLineMinColumn(
                    self.model,
                    model_line_index + 1,
                    view_line_end_index,
                ) == 1) {
                    // Wrapped lines should block indent guides.
                    option = if (view_line_start_index == 0) .block_subsequent else .block_all;
                }
                try result_repeat_count.append(allocator, count);
                try result_repeat_option.append(allocator, option);
                if (request_start == null) request_start = model_line_index + 1;
            } else if (request_start != null) {
                const counts = try self.model.guides().getLinesIndentGuides(
                    allocator,
                    request_start.?,
                    model_line_index,
                );
                defer allocator.free(counts);
                try result.appendSlice(allocator, counts);
                request_start = null;
            }
        }
        if (request_start != null) {
            const counts = try self.model.guides().getLinesIndentGuides(
                allocator,
                request_start.?,
                model_end.lineNumber,
            );
            defer allocator.free(counts);
            try result.appendSlice(allocator, counts);
        }

        const view_line_count = end_line_number - start_line_number + 1;
        const view_indents = try allocator.alloc(usize, view_line_count);
        @memset(view_indents, 0);
        var current_index: usize = 0;
        var i: usize = 0;
        while (i < result.items.len) : (i += 1) {
            var value = result.items[i];
            const count = @min(view_line_count - current_index, result_repeat_count.items[i]);
            const option = result_repeat_option.items[i];
            const block_at_index: usize = switch (option) {
                .block_all => 0,
                .block_subsequent => 1,
                .block_none => count,
            };
            var j: usize = 0;
            while (j < count) : (j += 1) {
                if (j == block_at_index) value = 0;
                view_indents[current_index] = value;
                current_index += 1;
            }
        }
        return view_indents;
    }

    /// Upstream `ViewModelLines.getActiveIndentGuide`: maps the view-line
    /// bounds to model lines, asks the model part, and maps the result back.
    pub fn getActiveIndentGuide(
        self: *ProjectedViewModelLines,
        view_line_number: usize,
        min_view_line_number: usize,
        max_view_line_number: usize,
    ) !IActiveIndentGuideInfo {
        const line_number = self.toValidViewLineNumber(view_line_number);
        if (self.identity) {
            return .{
                .startLineNumber = line_number,
                .endLineNumber = line_number,
                .indent = 0,
            };
        }
        const min_line_number = self.toValidViewLineNumber(min_view_line_number);
        const max_line_number = self.toValidViewLineNumber(max_view_line_number);

        const model_position = self.convertViewPositionToModelPosition(
            line_number,
            self.getLineMinColumn(line_number),
        );
        const model_min_position = self.convertViewPositionToModelPosition(
            min_line_number,
            self.getLineMinColumn(min_line_number),
        );
        const model_max_position = self.convertViewPositionToModelPosition(
            max_line_number,
            self.getLineMinColumn(max_line_number),
        );
        const result = try self.model.guides().getActiveIndentGuide(
            model_position.lineNumber,
            model_min_position.lineNumber,
            model_max_position.lineNumber,
        );

        const view_start_position = self.convertModelPositionToViewPosition(result.startLineNumber, 1, .None);
        const view_end_position = self.convertModelPositionToViewPosition(
            result.endLineNumber,
            self.model.getLineMaxColumn(result.endLineNumber),
            .None,
        );
        return .{
            .startLineNumber = view_start_position.lineNumber,
            .endLineNumber = view_end_position.lineNumber,
            .indent = result.indent,
        };
    }

    fn cloneGuide(guide: IndentGuide) IndentGuide {
        return .{
            .visibleColumn = guide.visibleColumn,
            .column = guide.column,
            .className = guide.className,
            .horizontalLine = guide.horizontalLine,
            .forWrappedLinesAfterColumn = guide.forWrappedLinesAfterColumn,
            .forWrappedLinesBeforeOrAtColumn = guide.forWrappedLinesBeforeOrAtColumn,
        };
    }

    // #endregion

    pub fn normalizePosition(self: *ProjectedViewModelLines, position: Position, affinity: PositionAffinity) Position {
        if (self.identity) return self.model.validatePosition(position);
        const info = self.getViewLineInfo(position.lineNumber);
        return self.projections.items[info.model_line - 1].normalizePosition(info.output_index, position, affinity);
    }

    pub fn interface(self: *ProjectedViewModelLines) ICursorSimpleModel {
        return .{
            .context = self,
            .getLineCount = struct {
                fn call(context: *anyopaque) usize {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).getLineCount();
                }
            }.call,
            .getLineContent = struct {
                fn call(context: *anyopaque, line_number: usize) []const u8 {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).getLineContent(line_number);
                }
            }.call,
            .getLineMinColumn = struct {
                fn call(context: *anyopaque, line_number: usize) usize {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).getLineMinColumn(line_number);
                }
            }.call,
            .getLineMaxColumn = struct {
                fn call(context: *anyopaque, line_number: usize) usize {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).getLineMaxColumn(line_number);
                }
            }.call,
            .getLineFirstNonWhitespaceColumn = struct {
                fn call(context: *anyopaque, line_number: usize) usize {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).getLineFirstNonWhitespaceColumn(line_number);
                }
            }.call,
            .getLineLastNonWhitespaceColumn = struct {
                fn call(context: *anyopaque, line_number: usize) usize {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).getLineLastNonWhitespaceColumn(line_number);
                }
            }.call,
            .normalizePosition = struct {
                fn call(context: *anyopaque, position: Position, affinity: PositionAffinity) Position {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).normalizePosition(position, affinity);
                }
            }.call,
            .getLineIndentColumn = struct {
                fn call(context: *anyopaque, line_number: usize) usize {
                    return @as(*ProjectedViewModelLines, @ptrCast(@alignCast(context))).getLineIndentColumn(line_number);
                }
            }.call,
        };
    }
};

pub const CoordinatesConverter = struct {
    lines: *ProjectedViewModelLines,

    pub fn init(lines: *ProjectedViewModelLines) CoordinatesConverter {
        return .{ .lines = lines };
    }

    fn fromContext(context: *anyopaque) *CoordinatesConverter {
        return @ptrCast(@alignCast(context));
    }

    fn convertViewPositionToModelPosition(context: *anyopaque, view_position: Position) Position {
        const self = fromContext(context);
        if (self.lines.identity) return self.lines.model.validatePosition(view_position);
        const info = self.lines.getViewLineInfo(view_position.lineNumber);
        const projection = &self.lines.projections.items[info.model_line - 1];
        const model_column = projection.getModelColumnOfViewPosition(info.output_index, view_position.column);
        return self.lines.model.validatePosition(Position.init(info.model_line, model_column));
    }

    fn convertViewRangeToModelRange(context: *anyopaque, view_range: Range) Range {
        const start = convertViewPositionToModelPosition(context, view_range.getStartPosition());
        const end = convertViewPositionToModelPosition(context, view_range.getEndPosition());
        return Range.init(start.lineNumber, start.column, end.lineNumber, end.column);
    }

    fn validateViewPosition(context: *anyopaque, view_position: Position, expected_model_position: Position) Position {
        const self = fromContext(context);
        if (self.lines.identity) return self.lines.model.validatePosition(expected_model_position);
        const info = self.lines.getViewLineInfo(view_position.lineNumber);
        const projection = &self.lines.projections.items[info.model_line - 1];
        var view_column = view_position.column;
        const min_column = projection.getViewLineMinColumn(self.lines.model, info.model_line, info.output_index);
        const max_column = projection.getViewLineMaxColumn(self.lines.model, info.model_line, info.output_index);
        if (view_column < min_column) view_column = min_column;
        if (view_column > max_column) view_column = max_column;

        const computed_model_column = projection.getModelColumnOfViewPosition(info.output_index, view_column);
        const computed_model_position = self.lines.model.validatePosition(Position.init(info.model_line, computed_model_column));
        if (computed_model_position.equals(expected_model_position)) {
            return Position.init(view_position.lineNumber, view_column);
        }
        return convertModelPositionToViewPosition(context, expected_model_position, .None, false, false);
    }

    fn validateViewRange(context: *anyopaque, view_range: Range, expected_model_range: Range) Range {
        const start = validateViewPosition(context, view_range.getStartPosition(), expected_model_range.getStartPosition());
        const end = validateViewPosition(context, view_range.getEndPosition(), expected_model_range.getEndPosition());
        return Range.init(start.lineNumber, start.column, end.lineNumber, end.column);
    }

    fn convertModelPositionToViewPosition(context: *anyopaque, model_position: Position, affinity: PositionAffinity, _: bool, _: bool) Position {
        const self = fromContext(context);
        const valid = self.lines.model.validatePosition(model_position);
        if (self.lines.identity) return valid;
        var line_index = valid.lineNumber - 1;
        var line_index_changed = false;
        while (line_index > 0 and !self.lines.projections.items[line_index].isVisible()) {
            line_index -= 1;
            line_index_changed = true;
        }
        if (!self.lines.projections.items[line_index].isVisible()) {
            // All preceding lines, including this one, are hidden.
            return Position.init(1, 1);
        }
        const delta = 1 + self.lines.prefix.getPrefixSum(line_index);
        if (line_index_changed) {
            const max_column = self.lines.model.getLineMaxColumn(line_index + 1);
            return self.lines.projections.items[line_index].getViewPositionOfModelPosition(delta, max_column, affinity);
        }
        return self.lines.projections.items[line_index].getViewPositionOfModelPosition(delta, valid.column, affinity);
    }

    fn convertModelRangeToViewRange(context: *anyopaque, model_range: Range, affinity: PositionAffinity) Range {
        if (model_range.isEmpty()) {
            const start = convertModelPositionToViewPosition(context, model_range.getStartPosition(), affinity, false, false);
            return Range.init(start.lineNumber, start.column, start.lineNumber, start.column);
        }
        const start = convertModelPositionToViewPosition(context, model_range.getStartPosition(), .Right, false, false);
        const end = convertModelPositionToViewPosition(context, model_range.getEndPosition(), .Left, false, false);
        return Range.init(start.lineNumber, start.column, end.lineNumber, end.column);
    }

    fn modelPositionIsVisible(context: *anyopaque, model_position: Position) bool {
        const self = fromContext(context);
        if (self.lines.identity) return model_position.lineNumber >= 1 and model_position.lineNumber <= self.lines.model.getLineCount();
        if (model_position.lineNumber < 1 or model_position.lineNumber > self.lines.projections.items.len) return false;
        return self.lines.projections.items[model_position.lineNumber - 1].isVisible();
    }

    fn getModelLineViewLineCount(context: *anyopaque, model_line_number: usize) usize {
        return fromContext(context).lines.getModelLineViewLineCount(model_line_number);
    }

    fn getViewLineNumberOfModelPosition(context: *anyopaque, model_line_number: usize, model_column: usize) usize {
        const self = fromContext(context);
        const lines = self.lines;
        if (lines.identity) return lines.toValidViewLineNumber(model_line_number);
        if (model_line_number < 1 or model_line_number > lines.projections.items.len) return 1;
        var line_index = model_line_number - 1;
        if (lines.projections.items[line_index].isVisible()) {
            const delta = 1 + lines.prefix.getPrefixSum(line_index);
            return lines.projections.items[line_index].getViewLineNumberOfModelPosition(delta, model_column);
        }
        while (line_index > 0 and !lines.projections.items[line_index].isVisible()) line_index -= 1;
        if (!lines.projections.items[line_index].isVisible()) return 1;
        const delta = 1 + lines.prefix.getPrefixSum(line_index);
        const max_column = lines.model.getLineMaxColumn(line_index + 1);
        return lines.projections.items[line_index].getViewLineNumberOfModelPosition(delta, max_column);
    }

    pub fn interface(self: *CoordinatesConverter) ICoordinatesConverter {
        return .{
            .context = self,
            .convertViewPositionToModelPosition = convertViewPositionToModelPosition,
            .convertViewRangeToModelRange = convertViewRangeToModelRange,
            .validateViewPosition = validateViewPosition,
            .validateViewRange = validateViewRange,
            .convertModelPositionToViewPosition = convertModelPositionToViewPosition,
            .convertModelRangeToViewRange = convertModelRangeToViewRange,
            .modelPositionIsVisible = modelPositionIsVisible,
            .getModelLineViewLineCount = getModelLineViewLineCount,
            .getViewLineNumberOfModelPosition = getViewLineNumberOfModelPosition,
        };
    }
};

fn rangeLess(_: void, a: Range, b: Range) bool {
    if (a.startLineNumber != b.startLineNumber) return a.startLineNumber < b.startLineNumber;
    if (a.startColumn != b.startColumn) return a.startColumn < b.startColumn;
    if (a.endLineNumber != b.endLineNumber) return a.endLineNumber < b.endLineNumber;
    return a.endColumn < b.endColumn;
}

fn normalizeLineRanges(allocator: Allocator, ranges: []const Range) ![]Range {
    if (ranges.len == 0) return allocator.alloc(Range, 0);

    const sorted = try allocator.dupe(Range, ranges);
    defer allocator.free(sorted);
    support_sort.unstable(Range, sorted, {}, rangeLess);

    var result: std.ArrayList(Range) = .empty;
    errdefer result.deinit(allocator);
    var current_start = sorted[0].startLineNumber;
    var current_end = sorted[0].endLineNumber;
    for (sorted[1..]) |range| {
        if (range.startLineNumber > current_end + 1) {
            try result.append(allocator, Range.init(current_start, 1, current_end, 1));
            current_start = range.startLineNumber;
            current_end = range.endLineNumber;
        } else if (range.endLineNumber > current_end) {
            current_end = range.endLineNumber;
        }
    }
    try result.append(allocator, Range.init(current_start, 1, current_end, 1));
    return try result.toOwnedSlice(allocator);
}

fn rangesEqual(a: []const Range, b: []const Range) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!Range.equalsRange(left, right)) return false;
    }
    return true;
}

test "ProjectedViewModelLines: maps wrapped view lines" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

    var ctx = try TestModel.init(std.testing.allocator, "abcdefghij\nkl", "nullLanguage");
    defer ctx.deinit();

    var lines = try ProjectedViewModelLines.init(std.testing.allocator, ctx.model, 4, 4, .None, .normal);
    defer lines.deinit();

    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());
    try std.testing.expectEqual(@as(usize, 1), lines.getModelLineNumber(1));
    try std.testing.expectEqual(@as(usize, 0), lines.getOutputLineIndex(1));
    try std.testing.expectEqual(@as(usize, 1), lines.getModelLineNumber(3));
    try std.testing.expectEqual(@as(usize, 2), lines.getOutputLineIndex(3));
    try std.testing.expectEqual(@as(usize, 2), lines.getModelLineNumber(4));

    const first = try lines.getViewLineData(1);
    try std.testing.expectEqualStrings("abcd", first.content);
    const third = try lines.getViewLineData(3);
    try std.testing.expectEqualStrings("ij", third.content);
    try std.testing.expect(!third.continuesWithWrappedLine);

    try std.testing.expectEqualStrings("abcd", lines.getLineContent(1));
    try std.testing.expectEqual(@as(usize, 1), lines.getLineMinColumn(2));
    try std.testing.expectEqual(@as(usize, 3), lines.getLineMaxColumn(3));
    try std.testing.expectEqual(@as(usize, 5), lines.getModelColumnOfViewPosition(2, 1));
    try std.testing.expectEqual(@as(usize, 7), lines.getModelColumnOfViewPosition(2, 3));
    try std.testing.expectEqual(@as(usize, 9), lines.getModelColumnOfViewPosition(3, 1));

    var converter = CoordinatesConverter.init(&lines);
    const iface = converter.interface();
    const view_position = iface.convertModelPositionToViewPosition(iface.context, Position.init(1, 5), .Right, false, false);
    try std.testing.expectEqual(@as(usize, 2), view_position.lineNumber);
    try std.testing.expectEqual(@as(usize, 1), view_position.column);
    const model_position = iface.convertViewPositionToModelPosition(iface.context, Position.init(2, 1));
    try std.testing.expectEqual(Position.init(1, 5), model_position);
}

test "ProjectedViewModelLines: wrapped lines block repeated indent guides" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

    var ctx = try TestModel.init(std.testing.allocator, "    abcdefghij", "nullLanguage");
    defer ctx.deinit();

    var lines = try ProjectedViewModelLines.init(std.testing.allocator, ctx.model, 4, 4, .None, .normal);
    defer lines.deinit();
    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());

    // The first wrapped row carries the indentation guide; the continuation
    // rows start at column 1 and block the repeated guide, as upstream
    // `IndentGuideRepeatOption.BlockSubsequent` does.
    const indents = try lines.getViewLinesIndentGuides(std.testing.allocator, 1, lines.getViewLineCount());
    defer std.testing.allocator.free(indents);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0, 0, 0 }, indents);
}

test "ProjectedViewModelLines: hidden areas remove view lines" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

    var ctx = try TestModel.init(std.testing.allocator, "a\nb\nc\nd", "nullLanguage");
    defer ctx.deinit();

    var lines = try ProjectedViewModelLines.init(std.testing.allocator, ctx.model, 80, 4, .None, .normal);
    defer lines.deinit();
    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());

    const hidden = [_]Range{Range.init(2, 1, 3, 1)};
    try std.testing.expect(try lines.setHiddenAreas(&hidden));
    try std.testing.expectEqual(@as(usize, 2), lines.getViewLineCount());
    try std.testing.expectEqual(@as(usize, 1), lines.getModelLineNumber(1));
    try std.testing.expectEqual(@as(usize, 4), lines.getModelLineNumber(2));
    try std.testing.expect(lines.isModelLineHidden(2));
    try std.testing.expect(!lines.isModelLineHidden(1));

    var converter = CoordinatesConverter.init(&lines);
    const iface = converter.interface();
    const mapped = iface.convertModelPositionToViewPosition(iface.context, Position.init(2, 1), .None, false, false);
    try std.testing.expectEqual(Position.init(1, 2), mapped);
    try std.testing.expect(!iface.modelPositionIsVisible(iface.context, Position.init(2, 1)));
    try std.testing.expect(iface.modelPositionIsVisible(iface.context, Position.init(4, 1)));

    // Setting the same ranges again does not change the mapping.
    try std.testing.expect(!try lines.setHiddenAreas(&hidden));
    try std.testing.expect(try lines.setHiddenAreas(&.{}));
    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());
}

test "ProjectedViewModelLines: disposing a view removes only its own hidden-area decorations" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;
    const a = std.testing.allocator;
    var ctx = try TestModel.init(a, "a\nb\nc\nd", "nullLanguage");
    defer ctx.deinit();
    var sibling = try ProjectedViewModelLines.init(a, ctx.model, 80, 4, .None, .normal);
    defer sibling.deinit();
    _ = try sibling.setHiddenAreas(&.{Range.init(3, 1, 3, 1)});
    const sibling_id = sibling.hidden_decoration_ids[0];

    // A virtualized diff reuses the document when its pane scrolls back.
    for (0..3) |_| {
        const detached_id = blk: {
            var lines = try ProjectedViewModelLines.init(a, ctx.model, 80, 4, .None, .normal);
            defer lines.deinit();
            _ = try lines.setHiddenAreas(&.{Range.init(2, 1, 2, 1)});
            break :blk lines.hidden_decoration_ids[0];
        };
        try std.testing.expect(ctx.model.getDecorationRange(detached_id) == null);
        try std.testing.expect(ctx.model.getDecorationRange(sibling_id) != null);
    }
}

test "ProjectedViewModelLines: hidden areas track edits as decorations" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;
    const InternalModelContentChangeEvent = @import("../textModelEvents.zig").InternalModelContentChangeEvent;

    var ctx = try TestModel.init(std.testing.allocator, "a\nb\nc\nd", "nullLanguage");
    defer ctx.deinit();
    var lines = try ProjectedViewModelLines.init(std.testing.allocator, ctx.model, 80, 4, .None, .normal);
    defer lines.deinit();
    try std.testing.expect(try lines.setHiddenAreas(&.{Range.init(2, 1, 3, 1)}));
    try std.testing.expectEqual(@as(usize, 2), lines.getViewLineCount());

    try ctx.model.onDidChangeContentWithContext(&lines, struct {
        fn cb(event: InternalModelContentChangeEvent, view_lines: *ProjectedViewModelLines) anyerror!void {
            try view_lines.applyRawChanges(&event.rawContentChangedEvent);
        }
    }.cb);

    // Insert a line before the fold; the tracked decoration moves down with
    // its content instead of hiding the newly inserted line.
    try ctx.applyEdit(Range.init(1, 2, 1, 2), "\nX");
    try std.testing.expectEqual(@as(usize, 3), lines.getViewLineCount());
    try std.testing.expect(!lines.isModelLineHidden(2));
    try std.testing.expect(lines.isModelLineHidden(3));
    try std.testing.expect(lines.isModelLineHidden(4));
}

test "ProjectedViewModelLines: incremental changes" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

    var ctx = try TestModel.init(std.testing.allocator, "abcdefghij\nkl", "nullLanguage");
    defer ctx.deinit();

    var lines = try ProjectedViewModelLines.init(std.testing.allocator, ctx.model, 4, 4, .None, .normal);
    defer lines.deinit();
    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());

    try ctx.applyEdit(Range.init(1, 5, 1, 5), "X");
    try lines.replaceLine(1);
    const data = try lines.getViewLineData(1);
    try std.testing.expectEqualStrings("abcd", data.content);
    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());

    try ctx.applyEdit(Range.init(2, 1, 2, 1), "Y\nZ");
    try lines.rebuildAll();
    try std.testing.expectEqual(@as(usize, 5), lines.getViewLineCount());
}

test "ProjectedViewModelLines: applies raw change events" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;
    const InternalModelContentChangeEvent = @import("../textModelEvents.zig").InternalModelContentChangeEvent;

    var ctx = try TestModel.init(std.testing.allocator, "abcdefghij\nkl", "nullLanguage");
    defer ctx.deinit();

    var lines = try ProjectedViewModelLines.init(std.testing.allocator, ctx.model, 4, 4, .None, .normal);
    defer lines.deinit();
    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());

    try ctx.model.onDidChangeContentWithContext(&lines, struct {
        fn cb(event: InternalModelContentChangeEvent, view_lines: *ProjectedViewModelLines) anyerror!void {
            try view_lines.applyRawChanges(&event.rawContentChangedEvent);
        }
    }.cb);

    try ctx.applyEdit(Range.init(1, 5, 1, 5), "X");
    try std.testing.expectEqual(@as(usize, 4), lines.getViewLineCount());

    try ctx.applyEdit(Range.init(2, 1, 2, 1), "Y\nZ");
    try std.testing.expectEqual(@as(usize, 5), lines.getViewLineCount());
}

test "ProjectedViewModelLines: identity mode for models too large for tokenization" {
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

    var ctx = try TestModel.init(std.testing.allocator, "abcdefghij\nkl\n    mnop", "nullLanguage");
    defer ctx.deinit();
    // Simulate a large file (>20 MiB or >300k lines) that triggers
    // upstream `ViewModelLinesFromModelAsIs` identity projection.
    ctx.model._isTooLargeForTokenization = true;

    var lines = try ProjectedViewModelLines.init(std.testing.allocator, ctx.model, 4, 4, .None, .normal);
    defer lines.deinit();

    try std.testing.expect(lines.identity);
    try std.testing.expectEqual(@as(usize, 0), lines.projections.items.len);
    try std.testing.expect(!lines.isStale(ctx.model.getLineCount()));
    try std.testing.expectEqual(@as(usize, 3), lines.getViewLineCount());
    try std.testing.expectEqual(@as(usize, 1), lines.getModelLineNumber(1));
    try std.testing.expectEqual(@as(usize, 0), lines.getOutputLineIndex(1));
    try std.testing.expectEqual(@as(usize, 1), lines.getModelLineViewLineCount(1));
    try std.testing.expectEqualStrings("abcdefghij", lines.getLineContent(1));
    try std.testing.expectEqual(@as(usize, 11), lines.getLineMaxColumn(1));
    try std.testing.expectEqual(@as(usize, 1), lines.getLineMinColumn(3));
    try std.testing.expectEqual(@as(usize, 5), lines.getLineFirstNonWhitespaceColumn(3));

    const data = try lines.getViewLineData(1);
    try std.testing.expectEqualStrings("abcdefghij", data.content);
    try std.testing.expect(!data.continuesWithWrappedLine);
    try std.testing.expectEqual(@as(usize, 1), data.minColumn);
    try std.testing.expectEqual(@as(usize, 11), data.maxColumn);

    // Wrapping changes and hidden areas are no-ops in identity mode, matching
    // upstream `ViewModelLinesFromModelAsIs`.
    try std.testing.expect(!try lines.setWrappingOptions(2, .Indent));
    try std.testing.expect(!try lines.setHiddenAreas(&.{Range.init(2, 1, 2, 1)}));
    try std.testing.expect(!lines.isModelLineHidden(2));
    try std.testing.expectEqual(@as(usize, 3), lines.getViewLineCount());

    var converter = CoordinatesConverter.init(&lines);
    const iface = converter.interface();
    try std.testing.expectEqual(Position.init(1, 7), iface.convertModelPositionToViewPosition(iface.context, Position.init(1, 7), .None, false, false));
    try std.testing.expectEqual(Position.init(1, 7), iface.convertViewPositionToModelPosition(iface.context, Position.init(1, 7)));
    try std.testing.expect(iface.modelPositionIsVisible(iface.context, Position.init(2, 1)));
    try std.testing.expectEqual(@as(usize, 2), iface.getViewLineNumberOfModelPosition(iface.context, 2, 1));

    const indents = try lines.getViewLinesIndentGuides(std.testing.allocator, 1, 3);
    defer std.testing.allocator.free(indents);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 0 }, indents);

    const brackets = try lines.getViewLinesBracketGuides(std.testing.allocator, 1, 3, null, .{
        .includeInactive = true,
        .horizontalGuides = .Disabled,
        .highlightActive = true,
    });
    defer {
        for (brackets) |*b| b.deinit(std.testing.allocator);
        std.testing.allocator.free(brackets);
    }
    try std.testing.expectEqual(@as(usize, 3), brackets.len);

    const active = try lines.getActiveIndentGuide(2, 1, 3);
    try std.testing.expectEqual(@as(usize, 0), active.indent);
}
