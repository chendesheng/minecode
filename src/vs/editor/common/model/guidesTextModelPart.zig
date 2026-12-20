// Port of `src/vs/editor/common/model/guidesTextModelPart.ts`.
//
// Terminal adaptation: bracket-pair guides are computed by this model part (as
// upstream) and painted by the terminal `indentGuides` view part. Class names
// are compiled into static strings because the terminal maps them to palette
// entries instead of applying CSS.
//
// The language folding rules (`offSide`) are read from the ported language
// service so blank-line guides follow the same rule as upstream.

const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const TextModel = @import("./textModel.zig").TextModel;
const TextModelPart = @import("./textModelPart.zig").TextModelPart;
const LanguageService = @import("../services/languageService.zig").LanguageService;
const computeIndentLevel = @import("./utils.zig").computeIndentLevel;
const CursorColumns = @import("../core/cursorColumns.zig").CursorColumns;
const Position = @import("../core/position.zig").Position;
const Range = @import("../core/range.zig").Range;
const strings = @import("../../../base/common/strings.zig");
const textModelGuides = @import("../textModelGuides.zig");
const IActiveIndentGuideInfo = textModelGuides.IActiveIndentGuideInfo;
const BracketGuideOptions = textModelGuides.BracketGuideOptions;
const IndentGuide = textModelGuides.IndentGuide;
const IndentGuideHorizontalLine = textModelGuides.IndentGuideHorizontalLine;

pub const GuidesTextModelPart = struct {
    part: TextModelPart = .{},
    model: *TextModel,
    language_service: *LanguageService,

    pub fn init(model: *TextModel, language_service: *LanguageService) GuidesTextModelPart {
        return .{ .model = model, .language_service = language_service };
    }

    pub fn dispose(self: *GuidesTextModelPart) void {
        self.part.dispose();
    }

    fn assertNotDisposed(self: *const GuidesTextModelPart) !void {
        try self.part.assertNotDisposed();
    }

    fn lineIndent(self: *GuidesTextModelPart, line_number: usize) !?usize {
        var content = try self.model.getLineContent(line_number);
        defer content.deinit();
        return computeIndentLevel(content.items, self.model.getOptions().tabSize);
    }

    fn isOffSide(self: *const GuidesTextModelPart) bool {
        const configuration = self.language_service.getLanguageConfiguration(self.model.getLanguageId()) orelse return false;
        const folding = configuration.folding orelse return false;
        return folding.offSide orelse false;
    }

    // Every blank line in a contiguous run shares its surrounding content lines.
    const BlankRun = struct { first: usize, last: usize, level: usize };

    fn guideLevel(self: *GuidesTextModelPart, line: usize, line_count: usize, indent_size: usize, off_side: bool, cached: *?BlankRun) !usize {
        if (cached.*) |run| {
            if (run.first <= line and line <= run.last) return run.level;
        }
        if (try self.lineIndent(line)) |indent| return ceilDiv(indent, indent_size);

        var first = line;
        const above = while (first > 1) : (first -= 1) {
            if (try self.lineIndent(first - 1)) |indent| break indent;
        } else null;
        var last = line;
        const below = while (last < line_count) : (last += 1) {
            if (try self.lineIndent(last + 1)) |indent| break indent;
        } else null;
        const level = getIndentLevelForWhitespaceLine(off_side, above, below, indent_size);
        cached.* = .{ .first = first, .last = last, .level = level };
        return level;
    }

    pub fn getActiveIndentGuide(
        self: *GuidesTextModelPart,
        line_number: usize,
        min_line_number: usize,
        max_line_number: usize,
    ) !IActiveIndentGuideInfo {
        try self.assertNotDisposed();
        const line_count = self.model.getLineCount();

        if (line_number < 1 or line_number > line_count) {
            return error.IllegalValueForLineNumber;
        }

        const options = self.model.getOptions();
        const off_side = self.isOffSide();

        var up_cache: ?BlankRun = null;
        var down_cache: ?BlankRun = null;
        const initial_indent = try self.guideLevel(line_number, line_count, options.indentSize, off_side, &up_cache);
        down_cache = up_cache;
        var indent = initial_indent;
        var start_line_number = line_number;
        var end_line_number = line_number;
        var go_up = true;
        var go_down = true;

        var distance: usize = 1;
        while ((go_up or go_down) and distance <= 50000) : (distance += 1) {
            const up_line_number = line_number -| distance;
            const up_level: ?usize = if (go_up and up_line_number >= 1 and (distance == 1 or up_line_number >= min_line_number))
                try self.guideLevel(up_line_number, line_count, options.indentSize, off_side, &up_cache)
            else
                null;
            const down_line_number = line_number +| distance;
            const down_level: ?usize = if (go_down and distance <= line_count - line_number and (distance == 1 or down_line_number <= max_line_number))
                try self.guideLevel(down_line_number, line_count, options.indentSize, off_side, &down_cache)
            else
                null;

            if (distance == 1) {
                if (down_level != null and down_level.? > initial_indent and down_level.? - initial_indent == 1) {
                    // This is the beginning of a scope, we have special handling here, since we want the
                    // child scope indent to be active, not the parent scope
                    go_up = false;
                    start_line_number = down_line_number;
                    end_line_number = start_line_number;
                    indent = down_level.?;
                    continue;
                }

                if (up_level != null and up_level.? > initial_indent and up_level.? - initial_indent == 1) {
                    // This is the end of a scope, just like above
                    go_down = false;
                    start_line_number = up_line_number;
                    end_line_number = start_line_number;
                    indent = up_level.?;
                    continue;
                }

                start_line_number = line_number;
                end_line_number = line_number;
                indent = initial_indent;
                if (indent == 0) {
                    // No need to continue
                    return .{ .startLineNumber = start_line_number, .endLineNumber = end_line_number, .indent = 0 };
                }
            }

            if (go_up) {
                if (up_level != null and up_level.? >= indent) {
                    start_line_number = up_line_number;
                } else {
                    go_up = false;
                }
            }
            if (go_down) {
                if (down_level != null and down_level.? >= indent) {
                    end_line_number = down_line_number;
                } else {
                    go_down = false;
                }
            }
        }

        return .{
            .startLineNumber = start_line_number,
            .endLineNumber = end_line_number,
            .indent = indent,
        };
    }

    /// Number of indentation guides to draw for each requested line. The
    /// returned slice is indexed by `lineNumber - startLineNumber` and is
    /// owned by the caller.
    pub fn getLinesIndentGuides(
        self: *GuidesTextModelPart,
        allocator: Allocator,
        start_line_number: usize,
        end_line_number: usize,
    ) ![]usize {
        try self.assertNotDisposed();
        const line_count = self.model.getLineCount();

        if (start_line_number < 1 or start_line_number > line_count) {
            return error.IllegalValueForStartLineNumber;
        }
        if (end_line_number < 1 or end_line_number > line_count) {
            return error.IllegalValueForEndLineNumber;
        }
        if (end_line_number < start_line_number) {
            return error.IllegalValueForEndLineNumber;
        }

        const options = self.model.getOptions();
        const off_side = self.isOffSide();

        const result = try allocator.alloc(usize, end_line_number - start_line_number + 1);
        errdefer allocator.free(result);

        var cached: ?BlankRun = null;
        for (result, start_line_number..) |*level, line_number| {
            level.* = try self.guideLevel(line_number, line_count, options.indentSize, off_side, &cached);
        }
        return result;
    }

    /// Bracket-pair guides for each requested line, using the model part's
    /// bracket-pair tree. The returned slice is indexed by
    /// `lineNumber - startLineNumber`; each list owns its guides and the slice
    /// itself is owned by the caller.
    pub fn getLinesBracketGuides(
        self: *GuidesTextModelPart,
        allocator: Allocator,
        start_line_number: usize,
        end_line_number: usize,
        active_position: ?Position,
        options: BracketGuideOptions,
    ) ![]std.ArrayList(IndentGuide) {
        try self.assertNotDisposed();
        const line_count = self.model.getLineCount();
        if (start_line_number < 1 or start_line_number > line_count) {
            return error.IllegalValueForStartLineNumber;
        }
        if (end_line_number < 1 or end_line_number > line_count) {
            return error.IllegalValueForEndLineNumber;
        }
        if (end_line_number < start_line_number) {
            return error.IllegalValueForEndLineNumber;
        }

        const result = try allocator.alloc(std.ArrayList(IndentGuide), end_line_number - start_line_number + 1);
        var initialized: usize = 0;
        errdefer {
            for (result[0..initialized]) |*line_guides| line_guides.deinit(allocator);
            allocator.free(result);
        }
        for (result) |*line_guides| {
            line_guides.* = .empty;
            initialized += 1;
        }

        // Upstream always includes single-line pairs.
        const include_single_line_pairs = true;

        const query_range = Range.init(
            start_line_number,
            1,
            end_line_number,
            self.model.getLineMaxColumn(end_line_number),
        );
        var bracket_pairs = try self.model.bracketPairs().getBracketPairsInRangeWithMinIndentation(query_range);
        defer bracket_pairs.deinit(self.model.getAllocator());

        var active_bracket_pair_range: ?Range = null;
        if (active_position) |position| {
            if (bracket_pairs.items.len > 0) {
                if (position.lineNumber >= start_line_number and position.lineNumber <= end_line_number) {
                    // We don't need to query the brackets again if the cursor is in the viewport.
                    var containing: ?Range = null;
                    for (bracket_pairs.items) |pair| {
                        if (Range.strictContainsPosition(&pair.pair.range, &position)) {
                            if (include_single_line_pairs or
                                pair.pair.range.startLineNumber != pair.pair.range.endLineNumber)
                            {
                                containing = pair.pair.range;
                            }
                        }
                    }
                    active_bracket_pair_range = containing;
                } else {
                    const Ctx = struct {
                        position: Position,
                        containing: ?Range = null,
                        fn visit(ctx: *@This(), pair: @import("./bracketPairsTextModelPart/bracketPairsImpl.zig").BracketPairInfo) !bool {
                            if (Range.strictContainsPosition(&pair.range, &ctx.position)) {
                                if (include_single_line_pairs or
                                    pair.range.startLineNumber != pair.range.endLineNumber)
                                {
                                    ctx.containing = pair.range;
                                }
                            }
                            return true;
                        }
                    };
                    var ctx = Ctx{ .position = position };
                    try self.model.bracketPairs().visitBracketPairsInRange(
                        Range.init(position.lineNumber, position.column, position.lineNumber, position.column),
                        &ctx,
                        Ctx.visit,
                    );
                    active_bracket_pair_range = ctx.containing;
                }
            }
        }

        const independent_color_pool_per_bracket_type =
            self.model.getOptions().bracketPairColorizationOptions.independentColorPoolPerBracketType;
        const color_provider = BracketPairGuidesClassNames{};

        const line_span = end_line_number - start_line_number + 1;
        if (line_span <= 128 and bracket_pairs.items.len > 0) {
            var line_counts: [128]u32 = @splat(0);
            for (bracket_pairs.items) |pair_info| {
                const pair = pair_info.pair;
                const closing_bracket_range = pair.closingBracketRange orelse continue;
                const is_active = if (active_bracket_pair_range) |active_range|
                    Range.equalsRange(active_range, pair.range)
                else
                    false;
                if (!is_active and !options.includeInactive) continue;
                const horizontal_guides = options.horizontalGuides == .Enabled or
                    (options.horizontalGuides == .EnabledForActive and is_active);
                if (pair.range.startLineNumber == pair.range.endLineNumber) {
                    if (include_single_line_pairs and horizontal_guides) {
                        line_counts[pair.range.startLineNumber - start_line_number] += 1;
                    }
                    continue;
                }
                const start_line = @max(pair.openingBracketRange.startLineNumber, start_line_number);
                const end_line = @min(closing_bracket_range.startLineNumber, end_line_number);
                if (start_line <= end_line) {
                    var l = start_line;
                    while (l <= end_line) : (l += 1) {
                        line_counts[l - start_line_number] += 1;
                    }
                }
                if (horizontal_guides) {
                    if (pair.openingBracketRange.startLineNumber >= start_line_number) {
                        line_counts[pair.openingBracketRange.startLineNumber - start_line_number] += 1;
                    }
                    if (closing_bracket_range.startLineNumber <= end_line_number) {
                        line_counts[closing_bracket_range.startLineNumber - start_line_number] += 1;
                    }
                }
            }
            for (result, 0..) |*line_guides, idx| {
                if (line_counts[idx] > 0) {
                    try line_guides.ensureTotalCapacity(allocator, line_counts[idx]);
                }
            }
        }

        for (bracket_pairs.items) |pair_info| {
            const pair = pair_info.pair;
            const closing_bracket_range = pair.closingBracketRange orelse continue;

            const is_active = if (active_bracket_pair_range) |active_range|
                Range.equalsRange(active_range, pair.range)
            else
                false;

            if (!is_active and !options.includeInactive) {
                continue;
            }

            const class_name = color_provider.getInlineClassNameWithActive(
                pair.nestingLevel,
                pair.nestingLevelOfEqualBracketType,
                independent_color_pool_per_bracket_type,
                options.highlightActive and is_active,
            );

            const start = pair.openingBracketRange.getStartPosition();
            const end = closing_bracket_range.getStartPosition();

            const horizontal_guides = options.horizontalGuides == .Enabled or
                (options.horizontalGuides == .EnabledForActive and is_active);

            if (pair.range.startLineNumber == pair.range.endLineNumber) {
                if (include_single_line_pairs and horizontal_guides) {
                    try result[pair.range.startLineNumber - start_line_number].append(allocator, try IndentGuide.init(
                        -1,
                        @intCast(pair.openingBracketRange.getEndPosition().column),
                        class_name,
                        .{ .top = false, .endColumn = end.column },
                        -1,
                        -1,
                    ));
                }
                continue;
            }

            const tab_size = self.model.getOptions().tabSize;
            const closing_line_content = try self.model.getLineContent(closing_bracket_range.startLineNumber);
            defer closing_line_content.deinit();
            const end_visible_column = CursorColumns.visibleColumnFromColumn(
                closing_line_content.items,
                end.column,
                tab_size,
            ) + 1;
            const start_visible_column = try self.getVisibleColumnFromPosition(pair.openingBracketRange.getStartPosition());
            const min_visible_column: usize = @intCast(pair_info.minVisibleColumnIndentation + 1);
            const guide_visible_column = @min(@min(start_visible_column, end_visible_column), min_visible_column);

            const render_horizontal_end_line_at_the_bottom = if (strings.firstNonWhitespaceIndex(closing_line_content.items)) |index|
                index + 1 < closing_bracket_range.startColumn
            else
                closing_bracket_range.startColumn > 0;

            const visible_guide_start_line_number = @max(start.lineNumber, start_line_number);
            const visible_guide_end_line_number = @min(end.lineNumber, end_line_number);

            const offset: usize = if (render_horizontal_end_line_at_the_bottom) 1 else 0;

            var l = visible_guide_start_line_number;
            while (l < visible_guide_end_line_number + offset) : (l += 1) {
                try result[l - start_line_number].append(allocator, try IndentGuide.init(
                    @intCast(guide_visible_column),
                    -1,
                    class_name,
                    null,
                    if (l == start.lineNumber) @intCast(start.column) else -1,
                    if (l == end.lineNumber) @intCast(end.column) else -1,
                ));
            }

            if (horizontal_guides) {
                if (start.lineNumber >= start_line_number and start_visible_column > guide_visible_column) {
                    try result[start.lineNumber - start_line_number].append(allocator, try IndentGuide.init(
                        @intCast(guide_visible_column),
                        -1,
                        class_name,
                        .{ .top = false, .endColumn = start.column },
                        -1,
                        -1,
                    ));
                }

                if (end.lineNumber <= end_line_number and end_visible_column > guide_visible_column) {
                    try result[end.lineNumber - start_line_number].append(allocator, try IndentGuide.init(
                        @intCast(guide_visible_column),
                        -1,
                        class_name,
                        .{ .top = !render_horizontal_end_line_at_the_bottom, .endColumn = end.column },
                        -1,
                        -1,
                    ));
                }
            }
        }

        for (result) |*line_guides| {
            support_sort.stable(IndentGuide, line_guides.items, {}, struct {
                fn lessThan(_: void, a: IndentGuide, b: IndentGuide) bool {
                    return a.visibleColumn < b.visibleColumn;
                }
            }.lessThan);
        }

        return result;
    }

    fn getVisibleColumnFromPosition(self: *GuidesTextModelPart, position: Position) !usize {
        var content = try self.model.getLineContent(position.lineNumber);
        defer content.deinit();
        return CursorColumns.visibleColumnFromColumn(
            content.items,
            position.column,
            self.model.getOptions().tabSize,
        ) + 1;
    }
};

/// Upstream `BracketPairGuidesClassNames`.
pub const BracketPairGuidesClassNames = struct {
    pub const activeClassName = "indent-active";

    pub fn getInlineClassName(
        self: BracketPairGuidesClassNames,
        nesting_level: usize,
        nesting_level_of_equal_bracket_type: usize,
        independent_color_pool_per_bracket_type: bool,
    ) []const u8 {
        return self.getInlineClassNameOfLevel(if (independent_color_pool_per_bracket_type)
            nesting_level_of_equal_bracket_type
        else
            nesting_level);
    }

    pub fn getInlineClassNameWithActive(
        self: BracketPairGuidesClassNames,
        nesting_level: usize,
        nesting_level_of_equal_bracket_type: usize,
        independent_color_pool_per_bracket_type: bool,
        active: bool,
    ) []const u8 {
        const level = if (independent_color_pool_per_bracket_type)
            nesting_level_of_equal_bracket_type
        else
            nesting_level;
        _ = self;
        return if (active) active_class_names[level % 30] else base_class_names[level % 30];
    }

    pub fn getInlineClassNameOfLevel(self: BracketPairGuidesClassNames, level: usize) []const u8 {
        _ = self;
        return base_class_names[level % 30];
    }
};

const base_class_names: [30][]const u8 = blk: {
    var names: [30][]const u8 = undefined;
    for (&names, 0..) |*name, level| {
        name.* = std.fmt.comptimePrint("bracket-indent-guide lvl-{d}", .{level});
    }
    break :blk names;
};

const active_class_names: [30][]const u8 = blk: {
    var names: [30][]const u8 = undefined;
    for (&names, 0..) |*name, level| {
        name.* = std.fmt.comptimePrint("bracket-indent-guide lvl-{d} indent-active", .{level});
    }
    break :blk names;
};

fn ceilDiv(value: usize, divisor: usize) usize {
    return value / divisor + @intFromBool(value % divisor != 0);
}

/// Upstream `_getIndentLevelForWhitespaceLine`.
pub fn getIndentLevelForWhitespaceLine(
    off_side: bool,
    above_content_line_indent: ?usize,
    below_content_line_indent: ?usize,
    indent_size: usize,
) usize {
    const above = above_content_line_indent orelse return 0;
    const below = below_content_line_indent orelse return 0;
    const size = @max(indent_size, 1);

    if (above < below) {
        return 1 + above / size;
    }

    if (above == below) {
        return ceilDiv(below, size);
    }

    if (off_side) {
        return ceilDiv(below, size);
    }

    return 1 + below / size;
}

test "guidesTextModelPart: whitespace line guide levels" {
    try std.testing.expectEqual(@as(usize, 0), getIndentLevelForWhitespaceLine(false, null, 4, 4));
    try std.testing.expectEqual(@as(usize, 2), getIndentLevelForWhitespaceLine(false, 4, 8, 4));
    try std.testing.expectEqual(@as(usize, 2), getIndentLevelForWhitespaceLine(false, 8, 8, 4));
    try std.testing.expectEqual(@as(usize, 2), getIndentLevelForWhitespaceLine(false, 8, 4, 4));
    try std.testing.expectEqual(@as(usize, 1), getIndentLevelForWhitespaceLine(true, 8, 4, 4));
    try std.testing.expectEqual(@as(usize, 3), getIndentLevelForWhitespaceLine(false, 9, 8, 4));
}

test "guidesTextModelPart: ceil division" {
    try std.testing.expectEqual(@as(usize, 0), ceilDiv(0, 4));
    try std.testing.expectEqual(@as(usize, 1), ceilDiv(1, 4));
    try std.testing.expectEqual(@as(usize, 2), ceilDiv(5, 4));
    try std.testing.expectEqual(@as(usize, 3), ceilDiv(9, 4));
}

test "guidesTextModelPart: bracket guide class names" {
    const provider = BracketPairGuidesClassNames{};
    try std.testing.expectEqualStrings("bracket-indent-guide lvl-0", provider.getInlineClassName(0, 4, false));
    try std.testing.expectEqualStrings("bracket-indent-guide lvl-4", provider.getInlineClassName(3, 4, true));
    try std.testing.expectEqualStrings("bracket-indent-guide lvl-1", provider.getInlineClassNameOfLevel(31));
    try std.testing.expectEqualStrings(
        "bracket-indent-guide lvl-2 indent-active",
        provider.getInlineClassNameWithActive(2, 0, false, true),
    );
}
