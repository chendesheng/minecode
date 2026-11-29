// Port of `src/vs/editor/common/model/bracketPairsTextModelPart/colorizedBracketPairsDecorationProvider.ts`.
//
// Decoration ids use stable range+level hashes (upstream uses strings).
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const TextModel = @import("../textModel.zig").TextModel;
const Model = @import("../../model.zig");
const ModelDecoration = Model.ModelDecoration;
const ModelDecorationOptions = Model.ModelDecorationOptions;
const TrackedRangeStickiness = Model.TrackedRangeStickiness;
const Range = @import("../../core/range.zig").Range;
const BracketInfo = @import("./bracketPairsImpl.zig").BracketInfo;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

/// Decoration provider that materializes bracket-pair colorization as
/// decorations with `bracket-highlighting-N` inline class names.
///
pub const ColorizedBracketPairsDecorationProvider = struct {
    const bracket_class_names: [30][]const u8 = blk: {
        var names: [30][]const u8 = undefined;
        for (0..30) |i| {
            names[i] = std.fmt.comptimePrint("bracket-highlighting-{d}", .{i});
        }
        break :blk names;
    };

    allocator: Allocator,
    textModel: *TextModel,
    _options: [30]ModelDecorationOptions,
    _unexpectedOption: ModelDecorationOptions,
    _onDidChange: Emitter(void),

    pub fn init(allocator: Allocator, textModel: *TextModel) ColorizedBracketPairsDecorationProvider {
        var self = ColorizedBracketPairsDecorationProvider{
            .allocator = allocator,
            .textModel = textModel,
            ._options = undefined,
            ._unexpectedOption = ModelDecorationOptions.init("BracketPairColorization", .NeverGrowsWhenTypingAtEdges),
            ._onDidChange = Emitter(void).init(allocator),
        };
        self._unexpectedOption.inlineClassName = "unexpected-closing-bracket";
        for (&self._options, 0..) |*options, i| {
            options.* = ModelDecorationOptions.init("BracketPairColorization", .NeverGrowsWhenTypingAtEdges);
            options.inlineClassName = bracket_class_names[i];
        }
        return self;
    }

    pub fn deinit(self: *ColorizedBracketPairsDecorationProvider) void {
        self._onDidChange.deinit();
    }

    /// Upstream `onDidChange`: fired when the bracket tree was rebuilt, which
    /// changes the colorization decorations even though no model decoration
    /// was edited directly.
    pub fn onDidChangeWithContext(self: *ColorizedBracketPairsDecorationProvider, ctx: anytype, callback: fn (void, @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChange.event(ctx, callback);
    }

    pub fn handleDidChange(self: *ColorizedBracketPairsDecorationProvider) void {
        self._onDidChange.fire({}) catch {};
    }

    pub fn getDecorationsInRange(self: *ColorizedBracketPairsDecorationProvider, range: Range, ownerId: usize, filterOutValidation: bool, onlyMinimapDecorations: bool) !ArrayList(ModelDecoration) {
        _ = filterOutValidation;
        // Upstream only requires an owner id to be supplied; a numeric owner
        // (for example the editor id used by the view model) does not filter
        // these model-wide decorations.
        _ = ownerId;
        var result = ArrayList(ModelDecoration).init(self.allocator);
        if (onlyMinimapDecorations) return result;
        if (!self.textModel.getOptions().bracketPairColorizationOptions.enabled) return result;

        var brackets = try self.textModel.bracketPairs().getBracketsInRange(range, true);
        defer brackets.deinit();
        const independent = self.textModel.getOptions().bracketPairColorizationOptions.independentColorPoolPerBracketType;
        for (brackets.items) |bracket| {
            const options = if (bracket.isInvalid) &self._unexpectedOption else blk: {
                const level: usize = if (independent)
                    bracket.nestingLevelOfEqualBracketType
                else
                    @intCast(bracket.nestingLevel);
                break :blk &self._options[level % self._options.len];
            };
            // Upstream keys the decoration by range + level. The port mirrors
            // that stability with a hash in the provider's high id range, so
            // repeated queries diff instead of re-adding every bracket.
            const id = bracketDecorationId(bracket);
            try result.append(.{
                .id = id,
                .ownerId = 0,
                .range = bracket.range,
                .options = options,
            });
        }
        return result;
    }

    fn bracketDecorationId(bracket: BracketInfo) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&bracket.range.startLineNumber));
        hasher.update(std.mem.asBytes(&bracket.range.startColumn));
        hasher.update(std.mem.asBytes(&bracket.range.endLineNumber));
        hasher.update(std.mem.asBytes(&bracket.range.endColumn));
        hasher.update(std.mem.asBytes(&bracket.nestingLevel));
        return (1 << 63) | (hasher.final() & ((1 << 63) - 1));
    }

    pub fn getDecorationsInRangeDefault(self: *ColorizedBracketPairsDecorationProvider, range: Range, ownerId: usize, filterOutValidation: bool) !ArrayList(ModelDecoration) {
        return self.getDecorationsInRange(range, ownerId, filterOutValidation, false);
    }

    pub fn getAllDecorations(self: *ColorizedBracketPairsDecorationProvider, ownerId: usize, filterOutValidation: bool) !ArrayList(ModelDecoration) {
        const fullRange = Range.init(1, 1, self.textModel.getLineCount(), self.textModel.getLineMaxColumn(self.textModel.getLineCount()));
        return self.getDecorationsInRange(fullRange, ownerId, filterOutValidation, false);
    }
};
