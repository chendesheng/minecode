// Terminal adaptation of editor decoration collections. The model owns all
// decoration ranges; the terminal view only reads them for painting.
const editorBrowser = @import("../../editorBrowser.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const model_types = @import("../../../common/model.zig");
const OverviewRulerLane = model_types.OverviewRulerLane;
const ModelDecorationOptions = model_types.ModelDecorationOptions;
const ModelDeltaDecoration = model_types.ModelDeltaDecoration;

pub const overview_find_color = [3]u8{ 96, 66, 22 };
pub const overview_current_find_color = [3]u8{ 150, 90, 0 };
pub const overview_bracket_color = [3]u8{ 92, 92, 92 };
pub const overview_word_color = [3]u8{ 78, 78, 78 };
pub const overview_word_strong_color = [3]u8{ 96, 80, 96 };

pub const DecorationOwner = struct {
    pub const find: usize = 1;
    pub const word: usize = 3;
    pub const hover: usize = 4;
    pub const search: usize = 5;
    pub const marker_selection: usize = 6;
    /// Vim incremental-search highlights. Separate from the Search view result
    /// range above, so the two never clear each other.
    pub const incremental_search: usize = 7;
    pub const find_match_preview: usize = 8;
};

pub const find_options = blk: {
    var options = makeDecorationOptions("findMatch", .Left, overview_find_color, 10, "editorOverviewRuler.findMatchForeground");
    options.showIfCollapsed = true;
    break :blk options;
};
pub const current_find_options = blk: {
    var options = makeDecorationOptions("currentFindMatch", .Full, overview_current_find_color, 13, "editorOverviewRuler.findMatchForeground");
    options.showIfCollapsed = true;
    break :blk options;
};
/// Port of `FindDecorations._FIND_MATCH_NO_OVERVIEW_DECORATION`: used when
/// match count exceeds 1000 so individual matches stay out of the overview
/// ruler tree (`_decorationsTree1`).
pub const find_no_overview_options = blk: {
    var options = makeDecorationOptions("findMatch", null, null, 10, null);
    options.showIfCollapsed = true;
    break :blk options;
};
/// Port of `FindDecorations._FIND_MATCH_ONLY_OVERVIEW_DECORATION`: merged
/// overview-ruler spans painted when match count exceeds 1000.
pub const find_only_overview_options = blk: {
    var options = ModelDecorationOptions.init("find-match-only-overview", .NeverGrowsWhenTypingAtEdges);
    options.overviewRuler = .{
        .position = .Left,
        .color = overview_find_color,
        .theme_id = "editorOverviewRuler.findMatchForeground",
    };
    break :blk options;
};
pub const find_scope_options = makeDecorationOptions("findScope", null, null, 0, null);
const bracket_options = makeDecorationOptions("bracket-match", .Right, overview_bracket_color, 0, "editorOverviewRuler.bracketMatchForeground");
const bracket_inline_options = makeDecorationOptions("bracket-match", null, null, 0, null);
const definition_options = scoped(makeDecorationOptions("goto-definition-link", null, null, 0, null));
const linked_options = blk: {
    var options = scoped(makeDecorationOptions("linked-editing-decoration", null, null, 0, null));
    options.stickiness = .AlwaysGrowsWhenTypingAtEdges;
    break :blk options;
};
const selection_options = scoped(makeDecorationOptions("selectionHighlight", .Center, overview_word_color, 0, "editorOverviewRuler.selectionHighlightForeground"));
const selection_inline_options = scoped(makeDecorationOptions("selectionHighlight", null, null, 0, null));
const word_text_options = makeDecorationOptions("wordHighlightText", .Center, overview_word_color, 0, "editorOverviewRuler.wordHighlightTextForeground");
const word_options = makeDecorationOptions("wordHighlight", .Center, overview_word_color, 0, "editorOverviewRuler.selectionHighlightForeground");
const word_strong_options = makeDecorationOptions("wordHighlightStrong", .Center, overview_word_strong_color, 0, "editorOverviewRuler.wordHighlightStrongForeground");
const hover_options = makeDecorationOptions("hoverHighlight", null, null, 0, null);
const range_highlight_options = makeDecorationOptions("rangeHighlight", null, null, 1, "editorOverviewRuler.rangeHighlightForeground");

fn scoped(options: ModelDecorationOptions) ModelDecorationOptions {
    var result = options;
    result.editor_scoped = true;
    return result;
}

fn makeDecorationOptions(
    comptime class_name: []const u8,
    lane: ?OverviewRulerLane,
    marker_color: ?[3]u8,
    z_index: usize,
    theme_id: ?[]const u8,
) ModelDecorationOptions {
    var options = ModelDecorationOptions.init(class_name, .NeverGrowsWhenTypingAtEdges);
    options.className = class_name;
    options.inlineClassName = class_name;
    options.overviewRuler = if (lane != null and marker_color != null)
        .{ .position = lane.?, .color = marker_color.?, .theme_id = theme_id }
    else
        null;
    options.zIndex = z_index;
    return options;
}

pub fn decorationOptions(kind: editorBrowser.DecorationKind, show_in_overview: bool) *const ModelDecorationOptions {
    return switch (kind) {
        .find_match => &find_options,
        .current_find_match => &current_find_options,
        .find_scope => &find_scope_options,
        .bracket_match => if (show_in_overview) &bracket_options else &bracket_inline_options,
        .hover_highlight => &hover_options,
        .linked_editing => &linked_options,
        .definition_link => &definition_options,
        .selection_highlight => if (show_in_overview) &selection_options else &selection_inline_options,
        .word_highlight_text => &word_text_options,
        .word_highlight => &word_options,
        .word_highlight_strong => &word_strong_options,
        .search_range_highlight => &range_highlight_options,
        .marker_selection_highlight => &range_highlight_options,
    };
}

/// A contribution-facing sink that writes model decorations directly,
/// without going through the view. The view reads the same model
/// decorations back for painting and the overview ruler.
pub const ModelDecorationSink = struct {
    model: *TextModel,
    owner: usize,

    /// Sink for the Vim incremental-search highlights. They reuse the find
    /// decoration kinds, so the view paints them with the same colors as
    /// Ctrl+F.
    pub fn incrementalSearch(model: *TextModel) ModelDecorationSink {
        return .{ .model = model, .owner = DecorationOwner.incremental_search };
    }

    pub fn context(self: *ModelDecorationSink) *anyopaque {
        return self;
    }

    pub fn set(sink_context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void {
        const self: *ModelDecorationSink = @ptrCast(@alignCast(sink_context orelse return));
        replaceModelDecorationsFor(self.model, self.owner, decorations) catch {};
    }
};

pub fn replaceModelDecorationsFor(
    model: *TextModel,
    owner: usize,
    decorations: []const editorBrowser.Decoration,
) !void {
    const allocator = model.getAllocator();
    try model.removeAllDecorationsWithOwnerId(owner);
    if (decorations.len == 0) return;

    const deltas = try allocator.alloc(ModelDeltaDecoration, decorations.len);
    defer allocator.free(deltas);
    for (decorations, 0..) |decoration, index| {
        deltas[index] = .{
            .range = decoration.range,
            .options = @constCast(decorationOptions(decoration.kind, decoration.show_in_overview_ruler)),
        };
    }

    const ids = try model.deltaDecorations(&.{}, deltas, owner);
    defer allocator.free(ids);
}

const find_preview_line = blk: {
    var options = makeDecorationOptions("rangeHighlight", null, null, 1, null);
    options.isWholeLine = true;
    break :blk options;
};
const find_preview_overview = makeDecorationOptions("rangeHighlight", .Full, .{ 100, 100, 100 }, 1, "editorOverviewRuler.rangeHighlightForeground");

/// The Go to Match quick-input action's temporary whole-line/ruler highlight.
pub fn setFindMatchPreview(model: *TextModel, range: ?@import("../../../common/core/range.zig").Range) !void {
    try model.removeAllDecorationsWithOwnerId(DecorationOwner.find_match_preview);
    const value = range orelse return;
    const ids = try model.deltaDecorations(&.{}, &.{
        .{ .range = value, .options = @constCast(&find_preview_line) },
        .{ .range = value, .options = @constCast(&find_preview_overview) },
    }, DecorationOwner.find_match_preview);
    model.getAllocator().free(ids);
}
