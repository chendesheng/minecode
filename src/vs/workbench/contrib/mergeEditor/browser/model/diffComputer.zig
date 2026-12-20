// Port of `src/vs/workbench/contrib/mergeEditor/browser/model/diffComputer.ts`.
//
// Adaptations:
// - `IEditorWorkerService.computeDiff` is not ported; diff computation is
//   synchronous. `MergeDiffComputer` supports both an explicit
//   `ILinesDiffComputer` (tests, algorithm callers) and the
//   `mergeEditor.diffAlgorithm` configuration observable (`smart` -> `legacy`,
//   `experimental` -> `advanced`). Configuration updates apply to the next
//   computation; upstream's reader-driven recompute is not wired into the
//   merge model yet.
// - `reader: IReader` is not part of `computeDiff`; the configuration
//   observable is read directly.
// - Diff computation is synchronous here instead of a worker promise. The
//   model freshness checks (version ids before/after, disposal) are preserved.
// - Upstream's trailing `assertFn` reports through the global error handler,
//   which this port does not have. The assertion body (minus the commented
//   character-range section) is kept as `changesAreAdjacent` and is not called.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const LineRange = @import("../../../../../editor/common/core/ranges/lineRange.zig").LineRange;
const TextModel = @import("../../../../../editor/common/model/textModel.zig").TextModel;
const editor_range_mapping = @import("../../../../../editor/common/diff/rangeMapping.zig");
const DiffRangeMapping = editor_range_mapping.RangeMapping;
const lines_diff_computers = @import("../../../../../editor/common/diff/linesDiffComputers.zig");
const ILinesDiffComputer = lines_diff_computers.ILinesDiffComputer;
const DiffAlgorithmName = lines_diff_computers.DiffAlgorithmName;
const MergeEditorLineRange = @import("./lineRange.zig").MergeEditorLineRange;
const mapping = @import("./mapping.zig");
const DetailedLineRangeMapping = mapping.DetailedLineRangeMapping;
const RangeMapping = mapping.RangeMapping;
const deinitDetailedDiffs = mapping.deinitDetailedDiffs;
const platformObservable = @import("../../../../../platform/observable/common/platformObservableUtils.zig");
const configuration = @import("../../../../../platform/configuration/common/configuration.zig");

pub const IMergeDiffComputerResult = struct {
    /// `null` means the models changed (or were disposed) while diffing.
    diffs: ?[]DetailedLineRangeMapping,
};

pub const IMergeDiffComputer = struct {
    context: *anyopaque,
    compute_diff: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        text_model1: *TextModel,
        text_model2: *TextModel,
    ) anyerror!IMergeDiffComputerResult,

    pub fn computeDiff(
        self: IMergeDiffComputer,
        allocator: Allocator,
        text_model1: *TextModel,
        text_model2: *TextModel,
    ) !IMergeDiffComputerResult {
        return self.compute_diff(self.context, allocator, text_model1, text_model2);
    }
};

/// Upstream `mergeEditor.diffAlgorithm` value, including the legacy aliases.
pub const MergeAlgorithm = enum { smart, experimental, legacy, advanced };

/// Upstream `mergeEditor.diffAlgorithm` aliases.
pub fn resolveMergeAlgorithm(value: []const u8) ?DiffAlgorithmName {
    if (std.mem.eql(u8, value, "smart")) return .legacy;
    if (std.mem.eql(u8, value, "experimental")) return .advanced;
    return DiffAlgorithmName.fromName(value);
}

pub const MergeDiffComputer = struct {
    /// Explicit computer for tests and callers that do not have a
    /// configuration service. `null` means resolve from `algorithm`.
    lines_diff_computer: ?ILinesDiffComputer,
    io: Io,
    algorithm: ?*platformObservable.ConfigurationObservable(MergeAlgorithm) = null,

    const Self = @This();

    pub fn init(lines_diff_computer: ILinesDiffComputer, io: Io) Self {
        return .{ .lines_diff_computer = lines_diff_computer, .io = io };
    }

    /// Resolves a built-in computer for the configured merge diff algorithm.
    /// The external package algorithms are not available in this port.
    pub fn forAlgorithm(algorithm: DiffAlgorithmName, io: Io) !Self {
        const computer = lines_diff_computers.getBuiltin(algorithm) orelse return error.DiffAlgorithmNotAvailable;
        return init(computer, io);
    }

    /// Reads `mergeEditor.diffAlgorithm` through an observable; aliases are
    /// resolved on every computation, mirroring upstream's map.
    pub fn initWithConfiguration(
        allocator: Allocator,
        io: Io,
        service: configuration.IConfigurationService,
    ) !Self {
        const algorithm = try platformObservable.observableConfigValue(
            MergeAlgorithm,
            allocator,
            service,
            "mergeEditor.diffAlgorithm",
            .advanced,
            null,
        );
        return .{ .lines_diff_computer = null, .io = io, .algorithm = algorithm };
    }

    pub fn deinit(self: *Self) void {
        if (self.algorithm) |algorithm| algorithm.destroy();
        self.algorithm = null;
    }

    /// The configured algorithm when constructed with a configuration service.
    pub fn currentAlgorithm(self: *Self) ?MergeAlgorithm {
        return if (self.algorithm) |algorithm| algorithm.get() else null;
    }

    fn configuredComputer(self: *Self) !ILinesDiffComputer {
        if (self.lines_diff_computer) |computer| return computer;
        const algorithm = self.algorithm orelse return error.DiffAlgorithmNotAvailable;
        const resolved = resolveMergeAlgorithm(@tagName(algorithm.get())) orelse .advanced;
        return lines_diff_computers.getBuiltin(resolved) orelse error.DiffAlgorithmNotAvailable;
    }

    pub fn interface(self: *Self) IMergeDiffComputer {
        return .{ .context = self, .compute_diff = computeDiffThunk };
    }

    fn computeDiffThunk(
        context: *anyopaque,
        allocator: Allocator,
        text_model1: *TextModel,
        text_model2: *TextModel,
    ) anyerror!IMergeDiffComputerResult {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.computeDiff(allocator, text_model1, text_model2);
    }

    pub fn computeDiff(
        self: *Self,
        allocator: Allocator,
        text_model1: *TextModel,
        text_model2: *TextModel,
    ) !IMergeDiffComputerResult {
        const input_version = text_model1.getVersionId();
        const output_version = text_model2.getVersionId();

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

        const total_lines = original_lines.items.len + modified_lines.items.len;
        const all_views = try allocator.alloc([]const u8, total_lines);
        defer allocator.free(all_views);
        const original_views = all_views[0..original_lines.items.len];
        const modified_views = all_views[original_lines.items.len..];
        for (original_lines.items, 0..) |line, index| original_views[index] = line.items;
        for (modified_lines.items, 0..) |line, index| modified_views[index] = line.items;

        var lines_diff_computer = try self.configuredComputer();
        var result = try lines_diff_computer.computeDiff(allocator, original_views, modified_views, .{
            .io = self.io,
            .ignoreTrimWhitespace = false,
            .maxComputationTimeMs = 0,
            .computeMoves = false,
        });
        defer result.deinit();

        if (text_model1._isDisposing() or text_model2._isDisposing()) {
            return .{ .diffs = null };
        }

        const changes = try allocator.alloc(DetailedLineRangeMapping, result.changes.len);
        var initialized: usize = 0;
        errdefer deinitDetailedDiffs(allocator, changes[0..initialized]);

        for (result.changes, 0..) |change, i| {
            var inner: ?[]RangeMapping = null;
            if (change.inner_changes) |inner_changes| {
                const converted = try allocator.alloc(RangeMapping, inner_changes.len);
                errdefer allocator.free(converted);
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

        const new_input_version = text_model1.getVersionId();
        const new_output_version = text_model2.getVersionId();
        if (input_version != new_input_version or output_version != new_output_version) {
            deinitDetailedDiffs(allocator, changes);
            return .{ .diffs = null };
        }

        return .{ .diffs = changes };
    }
};

/// Upstream `assertFn` body for the diff invariants. Kept for documentation;
/// the port has no global error reporter to notify.
pub fn changesAreAdjacent(changes: []const DetailedLineRangeMapping) bool {
    if (changes.len == 0) return true;
    if (changes[0].input_range.startLineNumber != changes[0].output_range.startLineNumber) {
        return false;
    }
    var i: usize = 1;
    while (i < changes.len) : (i += 1) {
        const m1 = changes[i - 1];
        const m2 = changes[i];
        const input_delta = @as(isize, @intCast(m2.input_range.startLineNumber)) -
            @as(isize, @intCast(m1.input_range.endLineNumberExclusive));
        const output_delta = @as(isize, @intCast(m2.output_range.startLineNumber)) -
            @as(isize, @intCast(m1.output_range.endLineNumberExclusive));
        if (input_delta != output_delta or
            m1.input_range.endLineNumberExclusive >= m2.input_range.startLineNumber or
            m1.output_range.endLineNumberExclusive >= m2.output_range.startLineNumber)
        {
            return false;
        }
    }
    return true;
}

pub fn toLineRange(range: LineRange) MergeEditorLineRange {
    return MergeEditorLineRange.fromLength(range.startLineNumber, range.length());
}

pub fn toRangeMapping(range_mapping: DiffRangeMapping) RangeMapping {
    return .{
        .input_range = range_mapping.originalRange,
        .output_range = range_mapping.modifiedRange,
    };
}

test "toLineRange and toRangeMapping" {
    const range = toLineRange(LineRange.init(2, 5));
    try std.testing.expectEqual(@as(usize, 2), range.startLineNumber);
    try std.testing.expectEqual(@as(usize, 5), range.endLineNumberExclusive);

    const mapping_value = toRangeMapping(DiffRangeMapping.init(
        @import("../../../../../editor/common/core/range.zig").Range.init(1, 1, 1, 3),
        @import("../../../../../editor/common/core/range.zig").Range.init(1, 1, 1, 4),
    ));
    try std.testing.expectEqual(@as(usize, 3), mapping_value.input_range.endColumn);
    try std.testing.expectEqual(@as(usize, 4), mapping_value.output_range.endColumn);
}

test "resolveMergeAlgorithm keeps upstream aliases" {
    try std.testing.expectEqual(DiffAlgorithmName.legacy, resolveMergeAlgorithm("smart").?);
    try std.testing.expectEqual(DiffAlgorithmName.advanced, resolveMergeAlgorithm("experimental").?);
    try std.testing.expectEqual(DiffAlgorithmName.advanced, resolveMergeAlgorithm("advanced").?);
    try std.testing.expectEqual(@as(?DiffAlgorithmName, null), resolveMergeAlgorithm("unknown"));
}
