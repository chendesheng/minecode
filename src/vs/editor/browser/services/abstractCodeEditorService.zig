// Port of editor registration, decoration types and transient properties in
// `src/vs/editor/browser/services/abstractCodeEditorService.ts`.
// The terminal resolves authored decoration background colors into typed
// model decoration options instead of inserting generated CSS selectors.
// Other CSS properties and per-range render option overrides remain gaps.
const std = @import("std");
const model_types = @import("../../common/model.zig");
const TextModel = @import("../../common/model/textModel.zig").TextModel;
const Range = @import("../../common/core/range.zig").Range;
const Color = @import("../../../base/common/color.zig").Color;
const event = @import("../../../base/common/event.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const code_editor_service = @import("codeEditorService.zig");
const TransientPropertyValue = code_editor_service.TransientPropertyValue;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// AbstractCodeEditorService keeps insertion order and publishes the
/// updated collection before notifying listeners. Native editor interfaces
/// use stable control identity in place of the browser editor id.
pub fn EditorRegistry(comptime Control: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        controls: std.ArrayList(Control) = .empty,
        on_add: event.Emitter(Control),
        on_remove: event.Emitter(Control),

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator, .on_add = .init(allocator), .on_remove = .init(allocator) };
        }

        pub fn deinit(self: *Self) void {
            self.on_add.deinit();
            self.on_remove.deinit();
            self.controls.deinit(self.allocator);
        }

        fn indexOf(self: *const Self, editor: Control) ?usize {
            for (self.controls.items, 0..) |current, index| {
                if (if (Control == code_editor_service.ICodeEditor) Control.same(current, editor) else current.context == editor.context) return index;
            }
            return null;
        }

        pub fn add(self: *Self, editor: Control) !void {
            if (self.indexOf(editor) != null) return;
            try self.controls.append(self.allocator, editor);
            self.on_add.fire(editor) catch |err| std.log.err("Editor registration listener failed: {s}", .{@errorName(err)});
        }

        pub fn remove(self: *Self, editor: Control) void {
            const index = self.indexOf(editor) orelse return;
            const removed = self.controls.orderedRemove(index);
            self.on_remove.fire(removed) catch |err| std.log.err("Editor removal listener failed: {s}", .{@errorName(err)});
        }

        pub fn list(self: *const Self) []const Control {
            return self.controls.items;
        }
    };
}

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

/// Port of `_transientWatchers` and `ModelTransientSettingWatcher` in
/// `src/vs/editor/browser/services/abstractCodeEditorService.ts`.
pub const TransientModelPropertyStore = struct {
    allocator: Allocator,
    watchers: std.StringHashMapUnmanaged(*Watcher) = .empty,
    on_did_change_transient_model_property: event.Emitter(*TextModel),

    const Watcher = struct {
        owner: *TransientModelPropertyStore,
        uri: []u8,
        values: std.StringHashMapUnmanaged(TransientPropertyValue) = .empty,
        dispose_listener: event.SignalSubscription,

        fn create(owner: *TransientModelPropertyStore, uri_key: []const u8, model: *TextModel) !*Watcher {
            const self = try owner.allocator.create(Watcher);
            errdefer owner.allocator.destroy(self);
            const uri_copy = try owner.allocator.dupe(u8, uri_key);
            errdefer owner.allocator.free(uri_copy);
            self.* = .{
                .owner = owner,
                .uri = uri_copy,
                .dispose_listener = undefined,
            };
            self.dispose_listener = try model._onWillDispose.listenDisposable(self, onModelWillDispose);
            return self;
        }

        fn deinit(self: *Watcher) void {
            self.dispose_listener.dispose();
            var it = self.values.iterator();
            while (it.next()) |entry| {
                self.owner.allocator.free(entry.key_ptr.*);
                freeValue(self.owner.allocator, entry.value_ptr.*);
            }
            self.values.deinit(self.owner.allocator);
            self.owner.allocator.free(self.uri);
            self.owner.allocator.destroy(self);
        }

        fn onModelWillDispose(_: void, self: *Watcher) !void {
            self.owner.removeWatcher(self);
        }

        fn get(self: *const Watcher, key: []const u8) ?TransientPropertyValue {
            return self.values.get(key);
        }

        fn set(self: *Watcher, key: []const u8, value: TransientPropertyValue) !void {
            if (value == .none) {
                if (self.values.fetchRemove(key)) |removed| {
                    self.owner.allocator.free(removed.key);
                    freeValue(self.owner.allocator, removed.value);
                }
                return;
            }
            const cloned = try cloneValue(self.owner.allocator, value);
            errdefer freeValue(self.owner.allocator, cloned);
            if (self.values.getPtr(key)) |slot| {
                freeValue(self.owner.allocator, slot.*);
                slot.* = cloned;
                return;
            }
            const key_copy = try self.owner.allocator.dupe(u8, key);
            errdefer self.owner.allocator.free(key_copy);
            try self.values.put(self.owner.allocator, key_copy, cloned);
        }
    };

    pub fn init(allocator: Allocator) TransientModelPropertyStore {
        return .{
            .allocator = allocator,
            .on_did_change_transient_model_property = .init(allocator),
        };
    }

    pub fn deinit(self: *TransientModelPropertyStore) void {
        var it = self.watchers.valueIterator();
        while (it.next()) |watcher| watcher.*.deinit();
        self.watchers.deinit(self.allocator);
        self.on_did_change_transient_model_property.deinit();
    }

    fn removeWatcher(self: *TransientModelPropertyStore, watcher: *Watcher) void {
        _ = self.watchers.remove(watcher.uri);
        watcher.deinit();
    }

    pub fn setTransientModelProperty(self: *TransientModelPropertyStore, model: *TextModel, key: []const u8, value: TransientPropertyValue) !void {
        const uri_key = try std_uri.resourceKey(self.allocator, model.uri());
        defer self.allocator.free(uri_key);

        const watcher = self.watchers.get(uri_key) orelse blk: {
            const created = try Watcher.create(self, uri_key, model);
            errdefer created.deinit();
            try self.watchers.put(self.allocator, created.uri, created);
            break :blk created;
        };

        const previous = watcher.get(key) orelse TransientPropertyValue.none;
        if (!TransientPropertyValue.eql(previous, value)) {
            try watcher.set(key, value);
            try self.on_did_change_transient_model_property.fire(model);
        }
    }

    pub fn getTransientModelProperty(self: *const TransientModelPropertyStore, model: *const TextModel, key: []const u8) ?TransientPropertyValue {
        const uri_key = std_uri.resourceKey(self.allocator, model.uri()) catch return null;
        defer self.allocator.free(uri_key);

        const watcher = self.watchers.get(uri_key) orelse return null;
        return watcher.get(key);
    }

    fn cloneValue(allocator: Allocator, value: TransientPropertyValue) !TransientPropertyValue {
        return switch (value) {
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            else => value,
        };
    }

    fn freeValue(allocator: Allocator, value: TransientPropertyValue) void {
        switch (value) {
            .string => |text| allocator.free(text),
            else => {},
        }
    }
};

// URI properties survive closing and reopening a model in this window.
pub const ModelProperties = struct {
    allocator: Allocator,
    properties: std.StringHashMapUnmanaged(TransientPropertyValue) = .empty,

    fn propertyKey(self: *@This(), resource: std.Uri, key: []const u8) ![]u8 {
        const uri = try std_uri.resourceKey(self.allocator, resource);
        defer self.allocator.free(uri);
        return std.mem.concat(self.allocator, u8, &.{ uri, "\x00", key });
    }
    pub fn setModelProperty(self: *@This(), resource: std.Uri, key: []const u8, value: TransientPropertyValue) !void {
        const k = try self.propertyKey(resource, key);
        errdefer self.allocator.free(k);
        const copy: TransientPropertyValue = if (value == .string) .{ .string = try self.allocator.dupe(u8, value.string) } else value;
        errdefer if (copy == .string) self.allocator.free(copy.string);
        const entry = try self.properties.getOrPut(self.allocator, k);
        if (entry.found_existing) {
            self.allocator.free(k);
            if (entry.value_ptr.* == .string) self.allocator.free(entry.value_ptr.string);
        }
        entry.value_ptr.* = copy;
    }
    pub fn getModelProperty(self: *@This(), resource: std.Uri, key: []const u8) ?TransientPropertyValue {
        if (self.properties.count() == 0) return null;
        const k = self.propertyKey(resource, key) catch return null;
        defer self.allocator.free(k);
        return self.properties.get(k);
    }
    pub fn deinit(self: *@This()) void {
        var it = self.properties.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.* == .string) self.allocator.free(entry.value_ptr.string);
        }
        self.properties.deinit(self.allocator);
    }
};
