// Port of `src/vs/editor/contrib/find/browser/findDecorations.ts`.
//
// Owns the find match, approximate overview-ruler, and scope decoration IDs
// directly on `TextModel` using `deltaDecorations` and
// `changeDecorationOptionsById`, reusing `IntervalNode`s across updates and
// switching the highlighted match in O(1). When `find_matches.len > 1000`,
// individual match decorations omit overview-ruler metadata so they stay in
// `_decorationsTree0` and merged approximate overview-ruler decorations are
// inserted into `_decorationsTree1`, matching upstream.
//
// Terminal adaptation:
// - Range highlighting for the current match is represented by switching the
//   match decoration's options to `currentFindMatch` instead of adding a
//   second whole-line `rangeHighlight` decoration.
// - Sorted match ranges are retained alongside the decoration IDs for O(log N)
//   navigation and compatibility with tests inspecting `matches`/`current`.
// - Callers that supply a custom `on_change` decoration sink (test fixtures)
//   bypass direct model ownership and receive the flat decoration slice.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Position = @import("../../../common/core/position.zig").Position;
const range_module = @import("../../../common/core/range.zig");
const Range = range_module.Range;
const model_types = @import("../../../common/model.zig");
const FindMatch = model_types.FindMatch;
const ModelDeltaDecoration = model_types.ModelDeltaDecoration;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const editorBrowser = @import("../../../browser/editorBrowser.zig");
const terminal_decorations = @import("../../../browser/widget/codeEditor/terminalModelDecorations.zig");

const OVERVIEW_RULER_APPROXIMATE_THRESHOLD: usize = 1000;

pub const FindDecorations = struct {
    allocator: Allocator,
    model: ?*TextModel = null,
    owner_id: usize = terminal_decorations.DecorationOwner.find,
    matches: []Range = &.{},
    decoration_ids: []u64 = &.{},
    overview_ruler_approximate_ids: []u64 = &.{},
    find_scope_ids: []u64 = &.{},
    highlighted_id: ?u64 = null,
    highlighted_no_overview: bool = false,
    current: ?Range = null,
    start_position: Position,
    find_scopes: ?[]Range = null,

    listener_context: ?*anyopaque = null,
    on_change: ?*const fn (context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void = null,

    pub fn init(allocator: Allocator, start_position: Position) FindDecorations {
        return .{
            .allocator = allocator,
            .start_position = start_position,
        };
    }

    pub fn initWithModel(allocator: Allocator, model: *TextModel, start_position: Position) FindDecorations {
        return .{
            .allocator = allocator,
            .model = model,
            .start_position = start_position,
        };
    }

    pub fn deinit(self: *FindDecorations) void {
        self.removeAllModelDecorations();
        self.allocator.free(self.matches);
        if (self.find_scopes) |scopes| self.allocator.free(scopes);
        self.matches = &.{};
        self.find_scopes = null;
        self.current = null;
    }

    /// Removes all decorations owned by this instance on `TextModel` and
    /// resets stored ranges, matching upstream `dispose()` for close/flush.
    pub fn clearDecorations(self: *FindDecorations) void {
        self.removeAllModelDecorations();
        self.allocator.free(self.matches);
        if (self.find_scopes) |scopes| self.allocator.free(scopes);
        self.matches = &.{};
        self.find_scopes = null;
        self.current = null;
        self.notify();
    }

    pub fn reset(self: *FindDecorations) void {
        self.clearDecorations();
    }

    fn removeAllModelDecorations(self: *FindDecorations) void {
        const model = self.model orelse return;
        const model_alloc = model.getAllocator();
        if (!model._isDisposing()) {
            const has_any = self.decoration_ids.len > 0 or
                self.overview_ruler_approximate_ids.len > 0 or
                self.find_scope_ids.len > 0;
            if (has_any) {
                model.beginDeferredDecorationsEmit();
                defer model.endDeferredDecorationsEmit();
                if (self.decoration_ids.len > 0) {
                    if (model.deltaDecorations(self.decoration_ids, &.{}, self.owner_id)) |empty| {
                        model_alloc.free(empty);
                    } else |_| {}
                }
                if (self.overview_ruler_approximate_ids.len > 0) {
                    if (model.deltaDecorations(self.overview_ruler_approximate_ids, &.{}, self.owner_id)) |empty| {
                        model_alloc.free(empty);
                    } else |_| {}
                }
                if (self.find_scope_ids.len > 0) {
                    if (model.deltaDecorations(self.find_scope_ids, &.{}, self.owner_id)) |empty| {
                        model_alloc.free(empty);
                    } else |_| {}
                }
            }
        }
        if (self.decoration_ids.len > 0) model_alloc.free(self.decoration_ids);
        if (self.overview_ruler_approximate_ids.len > 0) model_alloc.free(self.overview_ruler_approximate_ids);
        if (self.find_scope_ids.len > 0) model_alloc.free(self.find_scope_ids);
        self.decoration_ids = &.{};
        self.overview_ruler_approximate_ids = &.{};
        self.find_scope_ids = &.{};
        self.highlighted_id = null;
        self.highlighted_no_overview = false;
    }

    pub fn getCount(self: *const FindDecorations) usize {
        return self.matches.len;
    }

    pub fn getFindScope(self: *const FindDecorations) ?Range {
        if (self.model) |model| {
            if (self.find_scope_ids.len > 0) {
                if (model.getDecorationRange(self.find_scope_ids[0])) |range| return range;
            }
        }
        if (self.find_scopes) |scopes| {
            if (scopes.len > 0) return scopes[0];
        }
        return null;
    }

    pub fn getFindScopes(self: *const FindDecorations) ?[]const Range {
        if (self.find_scopes) |scopes| {
            if (scopes.len > 0) return scopes;
        }
        return null;
    }

    pub fn getStartPosition(self: *const FindDecorations) Position {
        return self.start_position;
    }

    pub fn setStartPosition(self: *FindDecorations, position: Position) void {
        self.start_position = position;
        _ = self.setCurrentFindMatch(null);
    }

    pub fn getDecorationRangeAt(self: *const FindDecorations, index: usize) ?Range {
        if (self.model) |model| {
            if (index < self.decoration_ids.len) {
                if (model.getDecorationRange(self.decoration_ids[index])) |range| return range;
            }
        }
        if (index < self.matches.len) return self.matches[index];
        return null;
    }

    /// One-based index of the match under `desired_range`, or zero when the
    /// range does not touch a match.
    pub fn getCurrentMatchesPosition(self: *const FindDecorations, desired_range: Range) usize {
        if (self.matches.len == 0) return 0;
        const desired_start = desired_range.getStartPosition();
        // Matches are sorted and non-overlapping, so end positions are
        // monotonically non-decreasing. Binary search for the first match with
        // `endPosition >= desired_start`.
        var lo: usize = 0;
        var hi: usize = self.matches.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (comparePosition(self.matches[mid].getEndPosition(), desired_start) < 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < self.matches.len and range_module.areIntersectingOrTouching(&self.matches[lo], &desired_range)) {
            return lo + 1;
        }
        return 0;
    }

    /// One-based index of the new current match, or zero when `next_match` is
    /// null or not in the match list. Updates only the old and new highlighted
    /// decoration options in O(1) on `TextModel`.
    pub fn setCurrentFindMatch(self: *FindDecorations, next_match: ?Range) usize {
        var new_current_id: ?u64 = null;
        var match_position: usize = 0;
        if (next_match) |wanted| {
            if (self.findExactMatchIndex(wanted)) |idx| {
                match_position = idx + 1;
                if (idx < self.decoration_ids.len) {
                    new_current_id = self.decoration_ids[idx];
                }
            }
        }

        const current_changed = !optionalRangeEql(self.current, next_match);
        self.current = next_match;

        if (self.model) |model| {
            if (self.highlighted_id != new_current_id) {
                model.beginDeferredDecorationsEmit();
                defer model.endDeferredDecorationsEmit();
                if (self.highlighted_id) |old_id| {
                    const base_options = if (self.highlighted_no_overview)
                        @constCast(&terminal_decorations.find_no_overview_options)
                    else
                        @constCast(&terminal_decorations.find_options);
                    model.changeDecorationOptionsById(old_id, base_options);
                    self.highlighted_id = null;
                }
                if (new_current_id) |new_id| {
                    self.highlighted_id = new_id;
                    model.changeDecorationOptionsById(new_id, @constCast(&terminal_decorations.current_find_options));
                }
            }
        }

        if (current_changed) self.notify();
        return match_position;
    }

    pub fn set(self: *FindDecorations, find_matches: []const FindMatch, find_scopes: ?[]const Range) !void {
        return self.setWithViewportHeight(find_matches, find_scopes, 24);
    }

    pub fn setWithViewportHeight(
        self: *FindDecorations,
        find_matches: []const FindMatch,
        find_scopes: ?[]const Range,
        viewport_height: usize,
    ) !void {
        const next_matches = try self.allocator.alloc(Range, find_matches.len);
        errdefer self.allocator.free(next_matches);
        for (find_matches, 0..) |match, index| {
            next_matches[index] = match.range;
        }

        var next_scopes: ?[]Range = null;
        errdefer if (next_scopes) |s| self.allocator.free(s);
        if (find_scopes) |scopes| {
            if (scopes.len > 0) {
                next_scopes = try self.allocator.dupe(Range, scopes);
            }
        }

        if (self.model) |model| {
            try self.syncModelDecorations(model, next_matches, next_scopes, viewport_height);
        }

        self.allocator.free(self.matches);
        self.matches = next_matches;

        if (self.find_scopes) |scopes| self.allocator.free(scopes);
        self.find_scopes = next_scopes;

        self.current = null;
        self.notify();
    }

    fn syncModelDecorations(
        self: *FindDecorations,
        model: *TextModel,
        next_matches: []const Range,
        next_scopes: ?[]const Range,
        viewport_height: usize,
    ) !void {
        const model_alloc = model.getAllocator();
        model.beginDeferredDecorationsEmit();
        defer model.endDeferredDecorationsEmit();

        const use_approx_overview = next_matches.len > OVERVIEW_RULER_APPROXIMATE_THRESHOLD;
        const match_options = if (use_approx_overview)
            @constCast(&terminal_decorations.find_no_overview_options)
        else
            @constCast(&terminal_decorations.find_options);

        var approx_deltas: std.ArrayList(ModelDeltaDecoration) = .empty;
        defer approx_deltas.deinit(self.allocator);
        if (use_approx_overview) {
            const line_count = @max(model.getLineCount(), 1);
            const height = @max(viewport_height, 1);
            // Terminal overview ruler has 1 cell per row; merge matches that
            // land within the same vertical bucket (at least 2 lines, matching
            // upstream's lower bound).
            const merge_lines_delta = @max(@as(usize, 2), (line_count + height - 1) / height);

            var prev_start = next_matches[0].startLineNumber;
            var prev_end = next_matches[0].endLineNumber;
            for (next_matches[1..]) |range| {
                if (prev_end + merge_lines_delta >= range.startLineNumber) {
                    if (range.endLineNumber > prev_end) prev_end = range.endLineNumber;
                } else {
                    try approx_deltas.append(self.allocator, .{
                        .range = Range.init(prev_start, 1, prev_end, 1),
                        .options = @constCast(&terminal_decorations.find_only_overview_options),
                    });
                    prev_start = range.startLineNumber;
                    prev_end = range.endLineNumber;
                }
            }
            try approx_deltas.append(self.allocator, .{
                .range = Range.init(prev_start, 1, prev_end, 1),
                .options = @constCast(&terminal_decorations.find_only_overview_options),
            });
        }

        const match_deltas = try self.allocator.alloc(ModelDeltaDecoration, next_matches.len);
        defer self.allocator.free(match_deltas);
        for (next_matches, 0..) |range, index| {
            match_deltas[index] = .{
                .range = range,
                .options = match_options,
            };
        }

        const new_ids = try model.deltaDecorations(self.decoration_ids, match_deltas, self.owner_id);
        if (self.decoration_ids.len > 0) model_alloc.free(self.decoration_ids);
        self.decoration_ids = new_ids;
        self.highlighted_id = null;
        self.highlighted_no_overview = use_approx_overview;

        const new_approx_ids = try model.deltaDecorations(self.overview_ruler_approximate_ids, approx_deltas.items, self.owner_id);
        if (self.overview_ruler_approximate_ids.len > 0) model_alloc.free(self.overview_ruler_approximate_ids);
        self.overview_ruler_approximate_ids = new_approx_ids;

        const scope_len = if (next_scopes) |s| s.len else 0;
        const scope_deltas = try self.allocator.alloc(ModelDeltaDecoration, scope_len);
        defer self.allocator.free(scope_deltas);
        if (next_scopes) |scopes| {
            for (scopes, 0..) |scope, index| {
                scope_deltas[index] = .{
                    .range = scope,
                    .options = @constCast(&terminal_decorations.find_scope_options),
                };
            }
        }
        const new_scope_ids = try model.deltaDecorations(self.find_scope_ids, scope_deltas, self.owner_id);
        if (self.find_scope_ids.len > 0) model_alloc.free(self.find_scope_ids);
        self.find_scope_ids = new_scope_ids;
    }

    pub fn matchBeforePosition(self: *const FindDecorations, position: Position) ?Range {
        if (self.matches.len == 0) return null;
        // Binary search for the first match whose `endPosition > position`.
        var lo: usize = 0;
        var hi: usize = self.matches.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (comparePosition(self.matches[mid].getEndPosition(), position) <= 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo > 0) return self.matches[lo - 1];
        return self.matches[self.matches.len - 1];
    }

    pub fn matchAfterPosition(self: *const FindDecorations, position: Position) ?Range {
        if (self.matches.len == 0) return null;
        // Binary search for the first match whose `startPosition >= position`.
        var lo: usize = 0;
        var hi: usize = self.matches.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (comparePosition(self.matches[mid].getStartPosition(), position) < 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < self.matches.len) return self.matches[lo];
        return self.matches[0];
    }

    fn findExactMatchIndex(self: *const FindDecorations, wanted: Range) ?usize {
        if (self.matches.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = self.matches.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const cmp = range_module.compareRangesUsingStarts(&self.matches[mid], &wanted);
            if (cmp < 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < self.matches.len and Range.equalsRange(self.matches[lo], wanted)) {
            return lo;
        }
        return null;
    }

    fn comparePosition(a: Position, b: Position) i32 {
        if (a.lineNumber != b.lineNumber) return if (a.lineNumber < b.lineNumber) -1 else 1;
        if (a.column != b.column) return if (a.column < b.column) -1 else 1;
        return 0;
    }

    fn optionalRangeEql(a: ?Range, b: ?Range) bool {
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        return Range.equalsRange(a.?, b.?);
    }

    fn notify(self: *FindDecorations) void {
        const listener = self.on_change orelse return;

        const extra: usize = (if (self.current != null) @as(usize, 1) else 0) +
            (if (self.find_scopes) |scopes| scopes.len else 0);
        const decorations = self.allocator.alloc(editorBrowser.Decoration, self.matches.len + extra) catch return;
        defer self.allocator.free(decorations);

        var count: usize = 0;
        for (self.matches) |range| {
            const kind: editorBrowser.DecorationKind = if (self.current != null and Range.equalsRange(range, self.current.?))
                .current_find_match
            else
                .find_match;
            decorations[count] = .{ .range = range, .kind = kind };
            count += 1;
        }
        if (self.find_scopes) |scopes| {
            for (scopes) |range| {
                decorations[count] = .{ .range = range, .kind = .find_scope };
                count += 1;
            }
        }

        listener(self.listener_context, decorations[0..count]);
    }
};

test "FindDecorations: current match and next/previous lookup" {
    const allocator = std.testing.allocator;
    var decorations = FindDecorations.init(allocator, Position.init(1, 1));
    defer decorations.deinit();

    const matches = [_]FindMatch{
        FindMatch.init(Range.init(1, 1, 1, 2), null),
        FindMatch.init(Range.init(1, 5, 1, 6), null),
        FindMatch.init(Range.init(2, 1, 2, 2), null),
    };
    try decorations.set(&matches, null);
    try std.testing.expectEqual(@as(usize, 3), decorations.getCount());
    try std.testing.expectEqual(@as(usize, 0), decorations.getCurrentMatchesPosition(Range.init(3, 1, 3, 1)));

    try std.testing.expectEqual(@as(usize, 2), decorations.setCurrentFindMatch(Range.init(1, 5, 1, 6)));
    try std.testing.expectEqual(@as(usize, 2), decorations.getCurrentMatchesPosition(Range.init(1, 5, 1, 5)));

    const before = decorations.matchBeforePosition(Position.init(2, 1)).?;
    try std.testing.expectEqual(@as(usize, 1), before.startLineNumber);
    try std.testing.expectEqual(@as(usize, 5), before.startColumn);

    const after = decorations.matchAfterPosition(Position.init(1, 2)).?;
    try std.testing.expectEqual(@as(usize, 5), after.startColumn);
}

test "FindDecorations: TextModel ID reuse, O(1) current highlight, and >1000 approximate overview ruler" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../../test/common/port/testSupport.zig").TestModel;

    // Build a 1200-line model so >1000 matches trigger approximate overview ruler.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..1200) |_| try text.appendSlice(allocator, "INFO line\n");
    var ctx = try TestModel.init(allocator, text.items, "plaintext");
    defer ctx.deinit();

    var decorations = FindDecorations.initWithModel(allocator, ctx.model, Position.init(1, 1));
    defer decorations.deinit();

    var matches = try allocator.alloc(FindMatch, 1200);
    defer allocator.free(matches);
    for (0..1200) |i| {
        matches[i] = FindMatch.init(Range.init(i + 1, 1, i + 1, 5), null);
    }

    try decorations.setWithViewportHeight(matches, null, 40);
    try std.testing.expectEqual(@as(usize, 1200), decorations.decoration_ids.len);
    try std.testing.expect(decorations.highlighted_no_overview);
    // All 1200 adjacent lines merge into far fewer approximate overview decorations.
    try std.testing.expect(decorations.overview_ruler_approximate_ids.len > 0);
    try std.testing.expect(decorations.overview_ruler_approximate_ids.len < 50);

    const overview_before = try ctx.model.getOverviewRulerDecorations(terminal_decorations.DecorationOwner.find, false);
    defer allocator.free(overview_before);
    try std.testing.expectEqual(decorations.overview_ruler_approximate_ids.len, overview_before.len);

    // Highlighting a match updates only that decoration's options in place.
    const first_id = decorations.decoration_ids[0];
    const second_id = decorations.decoration_ids[10];
    try std.testing.expectEqual(@as(usize, 1), decorations.setCurrentFindMatch(matches[0].range));
    try std.testing.expectEqual(@as(?u64, first_id), decorations.highlighted_id);
    try std.testing.expectEqualStrings("currentFindMatch", ctx.model.getDecorationOptions(first_id).?.className.?);

    try std.testing.expectEqual(@as(usize, 11), decorations.setCurrentFindMatch(matches[10].range));
    try std.testing.expectEqual(@as(?u64, second_id), decorations.highlighted_id);
    try std.testing.expectEqualStrings("findMatch", ctx.model.getDecorationOptions(first_id).?.className.?);
    try std.testing.expect(ctx.model.getDecorationOptions(first_id).?.overviewRuler == null);
    try std.testing.expectEqualStrings("currentFindMatch", ctx.model.getDecorationOptions(second_id).?.className.?);
    try std.testing.expect(ctx.model.getDecorationOptions(second_id).?.overviewRuler != null);

    // Updating matches reuses existing decoration IDs via deltaDecorations.
    const saved_first_id = decorations.decoration_ids[0];
    try decorations.setWithViewportHeight(matches[0..5], null, 40);
    try std.testing.expectEqual(saved_first_id, decorations.decoration_ids[0]);
    try std.testing.expect(!decorations.highlighted_no_overview);
    try std.testing.expectEqual(@as(usize, 0), decorations.overview_ruler_approximate_ids.len);

    // Clearing removes all model decorations cleanly.
    decorations.clearDecorations();
    const remaining = try ctx.model.getAllDecorations(terminal_decorations.DecorationOwner.find, false);
    defer allocator.free(remaining);
    try std.testing.expectEqual(@as(usize, 0), remaining.len);
}
