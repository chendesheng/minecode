// Port of the composite identity, label and listener subset of
// `src/vs/workbench/common/editor/sideBySideEditorInput.ts`. Rendering,
// save/revert forwarding and serialization are handled by the terminal editor
// services. Joined labels are owned UTF-8 slices, rebuilt on either side’s
// label event. The caller retains ownership of both editor inputs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const editor_input = @import("editorInput.zig");
const editor = @import("../editor.zig");
const factory_mod = @import("editorFactory.zig");
const IEditorSerializer = factory_mod.IEditorSerializer;
const EditorInput = editor_input.EditorInput;
const SignalSubscription = @import("../../../base/common/event.zig").SignalSubscription;
const Capabilities = editor.EditorInputCapabilities;

pub const ID = "workbench.editorinputs.sidebysideEditorInput";

/// DiffEditorInput extends SideBySideEditorInput in the browser. Both
/// composites share the subscriptions and override their label handling.
pub const SideListeners = struct {
    subscriptions: [7]?SignalSubscription = @splat(null),

    pub fn registerListeners(
        input: anytype,
        primary: *EditorInput,
        secondary: *EditorInput,
        comptime onCapabilities: fn (@TypeOf(input)) anyerror!void,
        comptime onLabel: fn (@TypeOf(input)) anyerror!void,
    ) !SideListeners {
        var listeners: SideListeners = .{};
        errdefer listeners.dispose();
        const slots = &listeners.subscriptions;
        slots[0] = try primary.on_will_dispose.listenSignal(&input.base, onSideDisposed);
        slots[1] = try secondary.on_will_dispose.listenSignal(&input.base, onSideDisposed);
        slots[2] = try primary.on_did_change_dirty.listenSignal(&input.base, EditorInput.fireDirty);
        slots[3] = try primary.on_did_change_capabilities.listenSignal(input, onCapabilities);
        slots[4] = try secondary.on_did_change_capabilities.listenSignal(input, onCapabilities);
        slots[5] = try primary.on_did_change_label.listenSignal(input, onLabel);
        slots[6] = try secondary.on_did_change_label.listenSignal(input, onLabel);
        return listeners;
    }

    fn onSideDisposed(base: *EditorInput) anyerror!void {
        base.dispose();
    }

    pub fn dispose(self: *SideListeners) void {
        for (&self.subscriptions) |*slot| {
            if (slot.*) |subscription| subscription.dispose();
            slot.* = null;
        }
    }
};

pub fn sideCapabilities(primary: *const EditorInput, secondary: *const EditorInput) u32 {
    const shared = Capabilities.RequiresTrust | Capabilities.Singleton | Capabilities.ForceReveal;
    return (primary.capabilities & ~Capabilities.CanSplitInGroup) |
        (secondary.capabilities & shared) | Capabilities.MultipleEditors;
}

pub const SideBySideEditorInput = struct {
    allocator: Allocator,
    base: EditorInput,
    primary: *EditorInput,
    secondary: *EditorInput,
    has_identical_sides: bool,
    preferred_name: ?[]u8 = null,
    joined_name: ?[]u8 = null,
    listeners: SideListeners = .{},
    owned_description: ?[]u8 = null,

    pub fn init(
        allocator: Allocator,
        preferred_name: ?[]const u8,
        preferred_description: ?[]const u8,
        secondary: *EditorInput,
        primary: *EditorInput,
    ) !*SideBySideEditorInput {
        const self = try allocator.create(SideBySideEditorInput);
        var base = EditorInput.init(allocator, ID);
        base.impl = self;
        base.matches_fn = matches;
        base.matches_untyped_fn = matchesUntyped;
        base.save_fn = saveHook;
        base.request_save_fn = requestSaveHook;
        base.revert_fn = revertHook;
        base.is_dirty_fn = isDirty;
        base.get_description_fn = getDescription;
        base.dispose_fn = dispose;
        self.* = .{
            .allocator = allocator,
            .base = base,
            .primary = primary,
            .secondary = secondary,
            .has_identical_sides = primary.matches(.{ .input = secondary }),
        };
        errdefer self.destroy();
        self.base.resource = if (self.has_identical_sides) primary.resource else null;
        self.base.capabilities = sideCapabilities(self.primary, self.secondary);
        if (preferred_name) |name| self.preferred_name = try allocator.dupe(u8, name);
        if (preferred_description) |description| self.owned_description = try allocator.dupe(u8, description);
        try self.updateLabels();
        self.listeners = try SideListeners.registerListeners(self, primary, secondary, onSideCapabilities, onSideLabel);
        return self;
    }

    fn dispose(base: *EditorInput) void {
        const self: *SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        self.listeners.dispose();
    }

    pub fn destroy(self: *SideBySideEditorInput) void {
        self.listeners.dispose();
        if (self.preferred_name) |name| self.allocator.free(name);
        if (self.joined_name) |name| self.allocator.free(name);
        if (self.owned_description) |description| self.allocator.free(description);
        self.base.deinit();
        self.allocator.destroy(self);
    }

    fn onSideCapabilities(self: *SideBySideEditorInput) anyerror!void {
        // Both sides forward their event even when the combined bits agree.
        self.base.capabilities = sideCapabilities(self.primary, self.secondary);
        try self.base.on_did_change_capabilities.fire({});
    }

    fn isDirty(base: *const EditorInput) bool {
        const self: *const SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.primary.isDirty();
    }

    fn onSideLabel(self: *SideBySideEditorInput) anyerror!void {
        try self.updateLabels();
        try self.base.fireLabel();
    }

    fn updateLabels(self: *SideBySideEditorInput) !void {
        const name = self.getPreferredName() orelse "";
        if (name.len != 0) {
            self.base.name = name;
        } else if (self.has_identical_sides) {
            self.base.name = self.primary.getName();
        } else {
            const joined = try std.fmt.allocPrint(self.allocator, "{s} - {s}", .{ self.secondary.getName(), self.primary.getName() });
            if (self.joined_name) |old| self.allocator.free(old);
            self.joined_name = joined;
            self.base.name = joined;
        }
    }

    fn getDescription(base: *const EditorInput, verbosity: editor.Verbosity) ?[]const u8 {
        const self: *const SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        if (self.getPreferredDescription()) |description| {
            if (description.len > 0) return description;
        }
        return if (self.has_identical_sides) self.primary.getDescription(verbosity) else null;
    }

    pub fn getPreferredName(self: *const SideBySideEditorInput) ?[]const u8 {
        return self.preferred_name;
    }

    pub fn getPreferredDescription(self: *const SideBySideEditorInput) ?[]const u8 {
        return self.owned_description;
    }

    fn requestSaveHook(base: *EditorInput, group: editor.GroupIdentifier, completion: ?editor_input.SaveCompletion) !void {
        const self: *SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.primary.requestSave(group, completion);
    }

    fn saveHook(base: *EditorInput, group: editor.GroupIdentifier) anyerror!editor_input.SaveResult {
        const self: *SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.primary.save(group);
    }

    fn revertHook(base: *EditorInput, group: editor.GroupIdentifier) anyerror!void {
        const self: *SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.primary.revert(group);
    }

    fn matchesUntyped(base: *const EditorInput, other: editor.UntypedEditorInput) bool {
        const self: *const SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        const other_primary = other.primary orelse return false;
        const other_secondary = other.secondary orelse return false;
        return self.primary.matches(.{ .untyped = other_primary.* }) and
            self.secondary.matches(.{ .untyped = other_secondary.* });
    }

    fn matches(base: *EditorInput, other: *EditorInput) bool {
        const self: *SideBySideEditorInput = @ptrCast(@alignCast(base.impl.?));
        const other_side_by_side = is(other) orelse return false;
        return self.primary.matches(.{ .input = other_side_by_side.primary }) and
            self.secondary.matches(.{ .input = other_side_by_side.secondary });
    }
};

pub fn is(input: *EditorInput) ?*SideBySideEditorInput {
    if (!std.mem.eql(u8, input.type_id, ID) or input.impl == null) return null;
    return @ptrCast(@alignCast(input.impl.?));
}

pub const SideBySideEditorSerializer = struct {
    allocator: Allocator,
    registry: *factory_mod.EditorFactoryRegistry,

    pub fn init(allocator: Allocator, registry: *factory_mod.EditorFactoryRegistry) SideBySideEditorSerializer {
        return .{ .allocator = allocator, .registry = registry };
    }

    pub fn interface(self: *SideBySideEditorSerializer) IEditorSerializer {
        return .{
            .context = self,
            .canSerialize = canSerialize,
            .serialize = serialize,
            .deserialize = deserialize,
        };
    }

    fn canSerialize(context: *anyopaque, input: *EditorInput) bool {
        const self: *SideBySideEditorSerializer = @ptrCast(@alignCast(context));
        const composite = is(input) orelse return false;
        const primary_serializer = self.registry.getEditorSerializer(composite.primary) orelse return false;
        const secondary_serializer = self.registry.getEditorSerializer(composite.secondary) orelse return false;
        return primary_serializer.canSerialize(primary_serializer.context, composite.primary) and
            secondary_serializer.canSerialize(secondary_serializer.context, composite.secondary);
    }

    fn serialize(context: *anyopaque, input: *EditorInput, allocator: Allocator) anyerror!?[]const u8 {
        const self: *SideBySideEditorSerializer = @ptrCast(@alignCast(context));
        const composite = is(input) orelse return null;
        const primary_serializer = self.registry.getEditorSerializer(composite.primary) orelse return null;
        const secondary_serializer = self.registry.getEditorSerializer(composite.secondary) orelse return null;
        const primary_data = (try primary_serializer.serialize(primary_serializer.context, composite.primary, allocator)) orelse return null;
        defer allocator.free(primary_data);
        const secondary_data = (try secondary_serializer.serialize(secondary_serializer.context, composite.secondary, allocator)) orelse return null;
        defer allocator.free(secondary_data);

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var root = std.json.ObjectMap{};
        const arena = scratch.allocator();
        try root.put(arena, "primarySerialized", .{ .string = primary_data });
        try root.put(arena, "secondarySerialized", .{ .string = secondary_data });
        try root.put(arena, "primaryTypeId", .{ .string = composite.primary.type_id });
        try root.put(arena, "secondaryTypeId", .{ .string = composite.secondary.type_id });
        if (composite.getPreferredName()) |name| try root.put(arena, "name", .{ .string = name });
        if (composite.getPreferredDescription()) |description| try root.put(arena, "description", .{ .string = description });
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try std.json.Stringify.value(std.json.Value{ .object = root }, .{}, &out.writer);
        return try out.toOwnedSlice();
    }

    fn deserialize(context: *anyopaque, data: []const u8) anyerror!?*EditorInput {
        const self: *SideBySideEditorSerializer = @ptrCast(@alignCast(context));
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch return null;
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |object| object,
            else => return null,
        };
        const primary_type = stringField(object, "primaryTypeId") orelse return null;
        const secondary_type = stringField(object, "secondaryTypeId") orelse return null;
        const primary_data = stringField(object, "primarySerialized") orelse return null;
        const secondary_data = stringField(object, "secondarySerialized") orelse return null;
        const primary_serializer = self.registry.getEditorSerializerByType(primary_type) orelse return null;
        const secondary_serializer = self.registry.getEditorSerializerByType(secondary_type) orelse return null;
        const primary = (try primary_serializer.deserialize(primary_serializer.context, primary_data)) orelse return null;
        var adopted = false;
        defer if (!adopted) primary_serializer.discardDeserialized(primary);
        const secondary = (try secondary_serializer.deserialize(secondary_serializer.context, secondary_data)) orelse return null;
        defer if (!adopted) secondary_serializer.discardDeserialized(secondary);
        const composite = try SideBySideEditorInput.init(self.allocator, stringField(object, "name"), stringField(object, "description"), secondary, primary);
        adopted = true;
        return &composite.base;
    }
};

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}
