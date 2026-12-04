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

    pub fn appendDecorationsInRange(
        self: *ColorizedBracketPairsDecorationProvider,
        range: Range,
        ownerId: usize,
        filterOutValidation: bool,
        onlyMinimapDecorations: bool,
        out: *std.ArrayList(ModelDecoration),
    ) !void {
        _ = filterOutValidation;
        // Upstream only requires an owner id to be supplied; a numeric owner
        // (for example the editor id used by the view model) does not filter
        // these model-wide decorations.
        _ = ownerId;
        if (onlyMinimapDecorations) return;
        const bp_options = self.textModel.getOptions().bracketPairColorizationOptions;
        if (!bp_options.enabled) return;

        const line_span = range.endLineNumber - range.startLineNumber + 1;
        if (line_span > 1) {
            try out.ensureUnusedCapacity(self.allocator, @min(line_span * 4, 256));
        }

        const Ctx = struct {
            provider: *ColorizedBracketPairsDecorationProvider,
            independent: bool,
            out: *std.ArrayList(ModelDecoration),

            fn visit(ctx: *@This(), bracket: BracketInfo) !bool {
                const options = if (bracket.isInvalid) &ctx.provider._unexpectedOption else blk: {
                    const level: usize = if (ctx.independent)
                        bracket.nestingLevelOfEqualBracketType
                    else
                        @intCast(bracket.nestingLevel);
                    break :blk &ctx.provider._options[level % ctx.provider._options.len];
                };
                // Upstream keys the decoration by range + level. The port mirrors
                // that stability with a hash in the provider's high id range, so
                // repeated queries diff instead of re-adding every bracket.
                try ctx.out.append(ctx.provider.allocator, .{
                    .id = bracketDecorationId(bracket),
                    .ownerId = 0,
                    .range = bracket.range,
                    .options = options,
                });
                return true;
            }
        };
        var ctx = Ctx{
            .provider = self,
            .independent = bp_options.independentColorPoolPerBracketType,
            .out = out,
        };
        try self.textModel.bracketPairs().visitBracketsInRange(range, true, &ctx, Ctx.visit);
    }

    pub fn getDecorationsInRange(self: *ColorizedBracketPairsDecorationProvider, range: Range, ownerId: usize, filterOutValidation: bool, onlyMinimapDecorations: bool) !std.ArrayList(ModelDecoration) {
        var result = std.ArrayList(ModelDecoration).init(self.allocator);
        errdefer result.deinit();
        try self.appendDecorationsInRange(range, ownerId, filterOutValidation, onlyMinimapDecorations, &result);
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

    pub fn getDecorationsInRangeDefault(self: *ColorizedBracketPairsDecorationProvider, range: Range, ownerId: usize, filterOutValidation: bool) !std.ArrayList(ModelDecoration) {
        return self.getDecorationsInRange(range, ownerId, filterOutValidation, false);
    }

    pub fn getAllDecorations(self: *ColorizedBracketPairsDecorationProvider, ownerId: usize, filterOutValidation: bool) !std.ArrayList(ModelDecoration) {
        const fullRange = Range.init(1, 1, self.textModel.getLineCount(), self.textModel.getLineMaxColumn(self.textModel.getLineCount()));
        return self.getDecorationsInRange(fullRange, ownerId, filterOutValidation, false);
    }
};
