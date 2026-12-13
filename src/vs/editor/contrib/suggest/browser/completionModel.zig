// Port of the portable filtering/selection subset of
// `src/vs/editor/contrib/suggest/browser/completionModel.ts`.
//
// Terminal adaptation: fuzzy subsequence scoring replaces upstream's full
// word-distance/snippet ranking. Items are ordered by preselect, score,
// sortText and label. Items borrow the suggest session's strings. The model
// owns its filter prefix, like the immutable string in upstream LineContext.

const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const completion = @import("../../../common/languages/completion.zig");
const Range = @import("../../../common/core/range.zig").Range;
const fuzzyScore = @import("../../../../base/common/filters.zig").fuzzyScore;
const SnippetSuggestions = @import("../../../common/config/editorOptions.zig").SnippetSuggestions;

pub const CompletionModel = struct {
    allocator: Allocator,
    items: []const completion.CompletionItem = &.{},
    filtered: std.array_list.Managed(*const completion.CompletionItem),
    selection: usize = 0,
    /// `editor.suggestSelection: never` keeps the list open without a
    /// selected item, so accept/move are no-ops until the user explicitly
    /// navigates.
    selection_enabled: bool = true,
    snippet_policy: SnippetSuggestions = .@"inline",
    /// Current filter prefix, retained for match highlighting.
    prefix: []const u8 = "",

    pub fn init(allocator: Allocator, items: []const completion.CompletionItem) !CompletionModel {
        var self = CompletionModel{
            .allocator = allocator,
            .items = items,
            .filtered = std.array_list.Managed(*const completion.CompletionItem).init(allocator),
        };
        errdefer self.filtered.deinit();
        for (items) |*item| {
            try self.filtered.append(item);
        }
        self.sortFiltered("");
        return self;
    }

    pub fn deinit(self: *CompletionModel) void {
        self.allocator.free(self.prefix);
        self.filtered.deinit();
    }

    pub fn count(self: *const CompletionModel) usize {
        return self.filtered.items.len;
    }

    pub fn isEmpty(self: *const CompletionModel) bool {
        return self.filtered.items.len == 0;
    }

    pub fn selected(self: *const CompletionModel) ?*const completion.CompletionItem {
        if (!self.selection_enabled or self.filtered.items.len == 0) return null;
        return self.filtered.items[@min(self.selection, self.filtered.items.len - 1)];
    }

    pub fn filter(self: *CompletionModel, prefix: []const u8) !void {
        const owned_prefix = try self.allocator.dupe(u8, prefix);
        self.allocator.free(self.prefix);
        self.prefix = owned_prefix;
        self.filtered.clearRetainingCapacity();
        for (self.items) |*item| {
            if (self.snippet_policy == .none and item.insert_text_rules & @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet) != 0) continue;
            const text = item.filter_text orelse item.label;
            if (fuzzyScore(owned_prefix, text) == null) continue;
            try self.filtered.append(item);
        }
        self.sortFiltered(owned_prefix);
        self.selection = @min(self.selection, self.filtered.items.len -| 1);
    }

    pub fn move(self: *CompletionModel, delta: isize) void {
        if (!self.selection_enabled) self.selection_enabled = true;
        if (self.filtered.items.len == 0) {
            self.selection = 0;
            return;
        }
        self.selection = offsetClamped(self.selection, delta, self.filtered.items.len - 1);
    }

    pub fn page(self: *CompletionModel, rows: usize, down: bool) void {
        const amount = @max(rows, 1);
        const target = if (down) self.selection +| amount else self.selection -| amount;
        self.selection = @min(target, self.filtered.items.len -| 1);
    }

    pub fn first(self: *CompletionModel) void {
        self.selection = 0;
    }

    pub fn last(self: *CompletionModel) void {
        self.selection = self.filtered.items.len -| 1;
    }

    fn sortFiltered(self: *CompletionModel, prefix: []const u8) void {
        support_sort.stable(*const completion.CompletionItem, self.filtered.items, SortContext{ .prefix = prefix, .policy = self.snippet_policy }, lessThan);
    }
};

const SortContext = struct { prefix: []const u8, policy: SnippetSuggestions };

fn isSnippet(item: *const completion.CompletionItem) bool {
    return item.insert_text_rules & @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet) != 0;
}

fn lessThan(context: SortContext, a: *const completion.CompletionItem, b: *const completion.CompletionItem) bool {
    const prefix = context.prefix;
    if (context.policy == .top or context.policy == .bottom) {
        const a_snippet = isSnippet(a);
        const b_snippet = isSnippet(b);
        if (a_snippet != b_snippet) return if (context.policy == .top) a_snippet else b_snippet;
    }
    if (a.preselect != b.preselect) return a.preselect;
    const a_score = fuzzyScore(prefix, a.filter_text orelse a.label) orelse std.math.minInt(i32);
    const b_score = fuzzyScore(prefix, b.filter_text orelse b.label) orelse std.math.minInt(i32);
    if (a_score != b_score) return a_score > b_score;
    const a_sort = a.sort_text orelse a.label;
    const b_sort = b.sort_text orelse b.label;
    const order = std.mem.order(u8, a_sort, b_sort);
    if (order != .eq) return order == .lt;
    return std.mem.order(u8, a.label, b.label) == .lt;
}

test "completionModel: prefix filter and stable ordering" {
    const allocator = std.testing.allocator;
    const items = [_]completion.CompletionItem{
        .{ .label = "beta", .insert_text = "beta", .sort_text = "2" },
        .{ .label = "alpha", .insert_text = "alpha", .sort_text = "1" },
        .{ .label = "alphabet", .insert_text = "alphabet", .sort_text = "1" },
        .{ .label = "gamma", .insert_text = "gamma", .sort_text = "3" },
    };
    var model = try CompletionModel.init(allocator, &items);
    defer model.deinit();
    var line = "alpha".*;
    try model.filter(line[0..2]);
    line[0] = 'x';
    try std.testing.expectEqualStrings("al", model.prefix);
    try std.testing.expectEqual(@as(usize, 2), model.count());
    try std.testing.expectEqualStrings("alpha", model.filtered.items[0].label);
    try std.testing.expectEqualStrings("alphabet", model.filtered.items[1].label);

    model.move(1);
    try std.testing.expectEqualStrings("alphabet", model.selected().?.label);
    model.move(10);
    try std.testing.expectEqualStrings("alphabet", model.selected().?.label);
    model.move(-10);
    try std.testing.expectEqualStrings("alpha", model.selected().?.label);
}

test "completionModel: keeps snippets and additional edits, honors preselect" {
    const allocator = std.testing.allocator;
    const extra_edits = [_]completion.TextEdit{.{ .range = Range.init(1, 1, 1, 1), .new_text = "x" }};
    const items = [_]completion.CompletionItem{
        .{ .label = "snippet", .insert_text = "snippet", .insert_text_rules = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet) },
        .{ .label = "extra", .insert_text = "extra", .additional_text_edits = &extra_edits },
        .{ .label = "z", .insert_text = "z", .sort_text = "2" },
        .{ .label = "a", .insert_text = "a", .sort_text = "2", .preselect = true },
    };
    var model = try CompletionModel.init(allocator, &items);
    defer model.deinit();
    try std.testing.expectEqual(@as(usize, 4), model.count());
    try std.testing.expectEqualStrings("a", model.filtered.items[0].label);
}

test "completionModel: disabled selection keeps the list but selects nothing" {
    const allocator = std.testing.allocator;
    const items = [_]completion.CompletionItem{.{ .label = "alpha", .insert_text = "alpha" }};
    var model = try CompletionModel.init(allocator, &items);
    defer model.deinit();
    try model.filter("a");
    model.selection_enabled = false;
    try std.testing.expect(model.selected() == null);
    model.move(1);
    try std.testing.expect(model.selection_enabled);
    try std.testing.expect(model.selected() != null);
}

test "completionModel: snippetSuggestions policy filters and ranks snippets" {
    const allocator = std.testing.allocator;
    const snippet_rule = @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet);
    const items = [_]completion.CompletionItem{
        .{ .label = "alpha", .insert_text = "alpha", .sort_text = "2" },
        .{ .label = "beta", .insert_text = "beta", .sort_text = "1", .insert_text_rules = snippet_rule },
    };
    var model = try CompletionModel.init(allocator, &items);
    defer model.deinit();

    model.snippet_policy = .none;
    try model.filter("");
    try std.testing.expectEqual(@as(usize, 1), model.count());
    try std.testing.expectEqualStrings("alpha", model.filtered.items[0].label);

    model.snippet_policy = .top;
    try model.filter("");
    try std.testing.expectEqualStrings("beta", model.filtered.items[0].label);

    model.snippet_policy = .bottom;
    try model.filter("");
    try std.testing.expectEqualStrings("alpha", model.filtered.items[0].label);
}
