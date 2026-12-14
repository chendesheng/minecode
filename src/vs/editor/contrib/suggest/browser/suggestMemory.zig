// Port of the selection-memory subset of
// `src/vs/editor/contrib/suggest/browser/suggestMemory.ts`.
//
// Terminal adaptation: the browser service persists one remembered label per
// language through `IStorageService`. The terminal keeps the same per-language
// MRU in memory for the lifetime of the suggest model; persistence is not
// available at this layer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const completion = @import("../../../common/languages/completion.zig");

pub const SuggestMemory = struct {
    allocator: Allocator,
    labels: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: Allocator) SuggestMemory {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SuggestMemory) void {
        for (self.labels.keys(), self.labels.values()) |key, value| {
            self.allocator.free(key);
            self.allocator.free(value);
        }
        self.labels.deinit(self.allocator);
    }

    /// Upstream Memory.select only considers preselection among top scores.
    pub fn first(prefix: []const u8, items: []const *const completion.CompletionItem) usize {
        if (items.len == 0) return 0;
        const score = @import("../../../../base/common/filters.zig").fuzzyScore;
        const top = score(prefix, items[0].filter_text orelse items[0].label);
        for (items, 0..) |item, index| {
            if (score(prefix, item.filter_text orelse item.label) != top) break;
            if (item.preselect) return index;
        }
        return 0;
    }

    /// Records the label accepted for `language_id`, replacing the previous
    /// memory for that language.
    pub fn memorize(self: *SuggestMemory, language_id: []const u8, label: []const u8) !void {
        if (self.labels.getEntry(language_id)) |entry| {
            const value = try self.allocator.dupe(u8, label);
            self.allocator.free(entry.value_ptr.*);
            entry.value_ptr.* = value;
            return;
        }
        const key = try self.allocator.dupe(u8, language_id);
        errdefer self.allocator.free(key);
        const value = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(value);
        try self.labels.put(self.allocator, key, value);
    }

    /// Index of the remembered label in `items`, or null.
    pub fn select(self: *const SuggestMemory, language_id: []const u8, items: []const *const completion.CompletionItem) ?usize {
        const label = self.labels.get(language_id) orelse return null;
        for (items, 0..) |item, index| {
            if (std.mem.eql(u8, item.label, label)) return index;
        }
        return null;
    }
};

test "suggestMemory: remembers one label per language" {
    var memory = SuggestMemory.init(std.testing.allocator);
    defer memory.deinit();
    const items = [_]completion.CompletionItem{
        .{ .label = "alpha", .insert_text = "alpha" },
        .{ .label = "beta", .insert_text = "beta" },
    };
    const pointers = [_]*const completion.CompletionItem{ &items[0], &items[1] };
    try memory.memorize("zig", "beta");
    try std.testing.expectEqual(@as(?usize, 1), memory.select("zig", &pointers));
    try std.testing.expectEqual(@as(?usize, null), memory.select("rust", &pointers));
    try memory.memorize("zig", "alpha");
    try std.testing.expectEqual(@as(?usize, 0), memory.select("zig", &pointers));
}
