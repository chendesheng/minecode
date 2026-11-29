// Port of the decoration type registry in
// `src/vs/editor/browser/services/abstractCodeEditorService.ts`.
// The terminal resolves authored decoration background colors into typed
// model decoration options instead of inserting generated CSS selectors.
// Other CSS properties and per-range render option overrides remain gaps.
const std = @import("std");
const model_types = @import("../../common/model.zig");
const TextModel = @import("../../common/model/textModel.zig").TextModel;
const Range = @import("../../common/core/range.zig").Range;
const Color = @import("../../../base/common/color.zig").Color;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const DecorationTypeRegistry = struct {
    allocator: Allocator,
    types: std.StringHashMapUnmanaged(*Entry) = .empty,
    // Current attachment corresponds to the extension-host editor locator.
    model: ?*TextModel = null,

    const Entry = struct {
        key: []u8,
        options: model_types.ModelDecorationOptions,
        ids: []u64 = &.{},
    };

    pub fn init(a: Allocator) DecorationTypeRegistry {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *DecorationTypeRegistry) void {
        self.clearEditor();
        var it = self.types.valueIterator();
        while (it.next()) |entry| self.destroy(entry.*);
        self.types.deinit(self.allocator);
    }

    fn destroy(self: *DecorationTypeRegistry, entry: *Entry) void {
        self.allocator.free(entry.key);
        self.allocator.destroy(entry);
    }

    pub fn registerDecorationType(self: *DecorationTypeRegistry, key: []const u8, value: Value) !void {
        if (self.types.contains(key)) return;
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        const name = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(name);
        var options = model_types.ModelDecorationOptions.init("exthost-api", .AlwaysGrowsWhenTypingAtEdges);
        options.className = name;
        if (value == .object) {
            if (value.object.get("backgroundColor")) |background| if (background == .string) {
                options.terminal_background = parseColor(background.string);
            };
            if (value.object.get("isWholeLine")) |whole| if (whole == .bool) {
                options.isWholeLine = whole.bool;
            };
            if (value.object.get("rangeBehavior")) |behavior| if (behavior == .integer) {
                options.stickiness = switch (behavior.integer) {
                    1 => .NeverGrowsWhenTypingAtEdges,
                    2 => .GrowsOnlyWhenTypingBefore,
                    3 => .GrowsOnlyWhenTypingAfter,
                    else => .AlwaysGrowsWhenTypingAtEdges,
                };
            };
        }
        entry.* = .{ .key = name, .options = options };
        try self.types.put(self.allocator, name, entry);
    }

    pub fn clearEditor(self: *DecorationTypeRegistry) void {
        const model = self.model orelse return;
        var it = self.types.valueIterator();
        while (it.next()) |entry| self.clearEntry(model, entry.*) catch {};
        self.model = null;
    }

    fn clearEntry(_: *DecorationTypeRegistry, model: *TextModel, entry: *Entry) !void {
        if (entry.ids.len == 0) return;
        const removed = try model.deltaDecorations(entry.ids, &.{}, 0);
        model.getAllocator().free(removed);
        model.getAllocator().free(entry.ids);
        entry.ids = &.{};
    }

    pub fn removeDecorationType(self: *DecorationTypeRegistry, key: []const u8) !void {
        const entry = self.types.get(key) orelse return;
        if (self.model) |model| try self.clearEntry(model, entry);
        _ = self.types.remove(key);
        self.destroy(entry);
    }

    pub fn setDecorationsByType(self: *DecorationTypeRegistry, model: *TextModel, key: []const u8, ranges: []const Range) !void {
        const entry = self.types.get(key) orelse return;
        if (self.model != model) self.clearEditor();
        self.model = model;
        if (entry.options.terminal_background == null) return;
        const deltas = try self.allocator.alloc(model_types.ModelDeltaDecoration, ranges.len);
        defer self.allocator.free(deltas);
        for (ranges, deltas) |range, *delta| delta.* = .{ .range = range, .options = &entry.options };
        const ids = try model.deltaDecorations(entry.ids, deltas, 0);
        if (entry.ids.len > 0) model.getAllocator().free(entry.ids);
        if (ids.len == 0) {
            model.getAllocator().free(ids);
            entry.ids = &.{};
        } else entry.ids = ids;
    }
};

fn parseColor(value: []const u8) ?Color {
    if (std.mem.startsWith(u8, value, "#")) return Color.fromHex(value) catch null;
    const rgba = std.mem.startsWith(u8, value, "rgba(");
    const rgb = std.mem.startsWith(u8, value, "rgb(");
    if ((!rgb and !rgba) or !std.mem.endsWith(u8, value, ")")) return null;
    var parts = std.mem.splitScalar(u8, value[if (rgba) @as(usize, 5) else 4 .. value.len - 1], ',');
    var channels: [3]u8 = undefined;
    for (&channels) |*channel| channel.* = std.fmt.parseInt(u8, std.mem.trim(u8, parts.next() orelse return null, " \t"), 10) catch return null;
    const alpha = if (rgba) std.fmt.parseFloat(f32, std.mem.trim(u8, parts.next() orelse return null, " \t")) catch return null else 1;
    if (!std.math.isFinite(alpha) or parts.next() != null) return null;
    return .{ .r = channels[0], .g = channels[1], .b = channels[2], .a = std.math.clamp(alpha, 0, 1) };
}
