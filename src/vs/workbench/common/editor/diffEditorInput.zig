// Port of `src/vs/workbench/common/editor/diffEditorInput.ts`.
// Virtual operands resolve concurrently on the window dispatcher in place
// of Promise.all. The terminal service supplies live models and disk snapshots
// and creates the diff widget after both sides have resolved.
const std = @import("std");
const Allocator = std.mem.Allocator;
const editor_input = @import("editorInput.zig");
const editor = @import("../editor.zig");
const factory_mod = @import("editorFactory.zig");
const EditorInput = editor_input.EditorInput;
const SignalSubscription = @import("../../../base/common/event.zig").SignalSubscription;

const resolver = @import("../../../editor/common/services/resolverService.zig");

pub const ID = "workbench.editors.diffEditorInput";

const Verbosity = editor.Verbosity;
const Capabilities = editor.EditorInputCapabilities;

// The pin computes these strings once per input. Own their bytes even if
// a side later replaces its name or description.
const Labels = struct {
    storage: std.heap.ArenaAllocator,
    preferred_name: ?[]const u8,
    preferred_description: ?[]const u8,
    name: []const u8,
    descriptions: [3]?[]const u8 = @splat(null),
    titles: [3][]const u8 = undefined,
    force_description: bool = false,

    fn computeLabel(a: Allocator, left: ?[]const u8, right: ?[]const u8, separator: []const u8) !?[]const u8 {
        const first = left orelse return null;
        const second = right orelse return null;
        if (first.len == 0 or second.len == 0) return null;
        if (std.mem.eql(u8, first, second)) return try a.dupe(u8, second);
        return try std.mem.concat(a, u8, &.{ first, separator, second });
    }

    fn computeLabels(allocator: Allocator, preferred_name: ?[]const u8, preferred_description: ?[]const u8, original: *EditorInput, modified: *EditorInput) !Labels {
        var labels: Labels = .{ .storage = .init(allocator), .preferred_name = null, .preferred_description = null, .name = "" };
        errdefer labels.storage.deinit();
        const a = labels.storage.allocator();
        if (preferred_name) |value| labels.preferred_name = try a.dupe(u8, value);
        if (preferred_description) |value| labels.preferred_description = try a.dupe(u8, value);
        const name = labels.preferred_name orelse "";
        const description = labels.preferred_description orelse "";
        if (name.len > 0) {
            labels.name = name;
        } else {
            const left = original.getName();
            const right = modified.getName();
            labels.name = try std.mem.concat(a, u8, &.{ left, " ↔ ", right });
            labels.force_description = std.mem.eql(u8, left, right);
        }

        if (description.len > 0) {
            labels.descriptions = @splat(description);
        } else {
            inline for (.{ Verbosity.SHORT, Verbosity.LONG }) |verbosity| {
                labels.descriptions[@backingInt(verbosity)] = try computeLabel(a, original.getDescription(verbosity), modified.getDescription(verbosity), " - ");
            }
            const left = original.getDescription(.MEDIUM);
            const right = modified.getDescription(.MEDIUM);
            labels.force_description = labels.force_description and (left orelse "").len != 0 and
                (right orelse "").len != 0 and !std.mem.eql(u8, left.?, right.?);
            if (left != null and right != null and (left.?.len > 0 or right.?.len > 0)) {
                var scratch = std.heap.ArenaAllocator.init(allocator);
                defer scratch.deinit();
                const shortened = try @import("../../../base/common/labels.zig").shorten(scratch.allocator(), &.{ left, right }, std.fs.path.sep);
                labels.descriptions[@backingInt(Verbosity.MEDIUM)] = try computeLabel(a, shortened[0], shortened[1], " - ");
            }
        }

        const preferred_title = if (name.len > 0 and description.len > 0)
            try std.mem.concat(a, u8, &.{ name, " ", description })
        else
            labels.preferred_name orelse description;
        inline for (.{ Verbosity.SHORT, Verbosity.MEDIUM, Verbosity.LONG }) |verbosity| {
            const title = try computeLabel(a, original.getTitle(verbosity), modified.getTitle(verbosity), " ↔ ") orelse labels.name;
            labels.titles[@backingInt(verbosity)] = if (preferred_title.len > 0)
                try std.mem.concat(a, u8, &.{ preferred_title, " (", title, ")" })
            else
                title;
        }
        return labels;
    }
};

pub const DiffEditorInput = struct {
    allocator: Allocator,
    base: EditorInput,
    original: *EditorInput,
    modified: *EditorInput,
    labels: Labels,
    subscriptions: [7]?SignalSubscription = @splat(null),

    /// The owner keeps this join at a stable address until completion or
    /// cancellation. A null URI means the side already has a snapshot.
    pub const ModelResolution = struct {
        requests: [2]?resolver.ModelReferenceRequest = @splat(null),
        references: [2]?resolver.ModelReference = @splat(null),
        context: *anyopaque,
        complete: *const fn (*anyopaque, ?anyerror) void,

        pub fn start(self: *ModelResolution, models: resolver.ITextModelService, resources: [2]?std.Uri) !void {
            errdefer self.dispose();
            inline for (0..2) |i| {
                if (resources[i]) |uri| {
                    self.requests[i] = try models.createModelReference(uri, .{
                        .context = self,
                        .complete = struct {
                            fn ready(context: *anyopaque, result: resolver.ModelReferenceResult) void {
                                const join: *ModelResolution = @ptrCast(@alignCast(context));
                                join.requests[i] = null;
                                switch (result) {
                                    .failure => |err| return join.complete(join.context, err),
                                    .resolved => |ref| join.references[i] = ref,
                                }
                                if (join.requests[1 - i] == null) join.complete(join.context, null);
                            }
                        }.ready,
                    });
                }
            }
        }

        pub fn dispose(self: *ModelResolution) void {
            for (self.requests) |request| if (request) |pending| pending.cancel();
            self.requests = @splat(null);
            for (&self.references) |*entry| if (entry.*) |*ref| ref.dispose();
            self.references = @splat(null);
        }
    };

    pub fn init(
        allocator: Allocator,
        preferred_name: ?[]const u8,
        preferred_description: ?[]const u8,
        original: *EditorInput,
        modified: *EditorInput,
    ) !*DiffEditorInput {
        const self = try allocator.create(DiffEditorInput);
        errdefer allocator.destroy(self);
        var base = EditorInput.init(allocator, ID);
        base.impl = self;
        base.editor_id = commonEditorId(original, modified);
        base.matches_fn = matches;
        base.matches_untyped_fn = matchesUntyped;
        base.is_dirty_fn = isDirty;
        base.save_fn = saveHook;
        base.request_save_fn = requestSaveHook;
        base.revert_fn = revertHook;
        base.get_description_fn = getDescription;
        base.get_title_fn = getTitle;
        self.* = .{
            .allocator = allocator,
            .base = base,
            .original = original,
            .modified = modified,
            .labels = try Labels.computeLabels(allocator, preferred_name, preferred_description, original, modified),
        };
        errdefer self.base.deinit();
        errdefer self.labels.storage.deinit();
        self.applyLabels();
        self.base.capabilities = self.getCapabilities();
        try self.registerSideListeners();
        return self;
    }

    fn getDescription(base: *const EditorInput, verbosity: Verbosity) ?[]const u8 {
        const self: *const DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.labels.descriptions[@backingInt(verbosity)];
    }

    fn getTitle(base: *const EditorInput, verbosity: Verbosity) []const u8 {
        const self: *const DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.labels.titles[@backingInt(verbosity)];
    }

    fn applyLabels(self: *DiffEditorInput) void {
        self.base.name = self.labels.name;
        self.base.description = self.base.getDescription(.MEDIUM);
    }

    fn getCapabilities(self: *const DiffEditorInput) u32 {
        return self.modified.capabilities | Capabilities.MultipleEditors |
            (if (self.labels.force_description) Capabilities.ForceDescription else @as(u32, 0));
    }

    fn commonEditorId(original: *EditorInput, modified: *EditorInput) ?[]const u8 {
        const original_id = original.editor_id orelse return null;
        const modified_id = modified.editor_id orelse return null;
        return if (std.mem.eql(u8, original_id, modified_id)) modified_id else null;
    }

    fn registerSideListeners(self: *DiffEditorInput) !void {
        errdefer self.detachSideListeners();
        self.subscriptions[0] = try self.modified.on_did_change_dirty.listenDisposable(self, onSideDirty);
        self.subscriptions[1] = try self.original.on_did_change_capabilities.listenDisposable(self, onSideCapabilities);
        self.subscriptions[2] = try self.modified.on_did_change_capabilities.listenDisposable(self, onSideCapabilities);
        self.subscriptions[3] = try self.original.on_did_change_label.listenDisposable(self, onSideLabel);
        self.subscriptions[4] = try self.modified.on_did_change_label.listenDisposable(self, onSideLabel);
        self.subscriptions[5] = try self.original.on_will_dispose.listenDisposable(self, onSideDisposed);
        self.subscriptions[6] = try self.modified.on_will_dispose.listenDisposable(self, onSideDisposed);
    }

    fn detachSideListeners(self: *DiffEditorInput) void {
        for (&self.subscriptions) |*subscription| {
            if (subscription.*) |value| value.dispose();
            subscription.* = null;
        }
    }

    fn onSideDirty(_: void, self: *DiffEditorInput) anyerror!void {
        try self.base.fireDirty();
    }

    fn onSideCapabilities(_: void, self: *DiffEditorInput) anyerror!void {
        try self.base.setCapabilities(self.getCapabilities());
    }

    fn onSideLabel(_: void, self: *DiffEditorInput) anyerror!void {
        try self.base.fireLabel();
    }

    fn onSideDisposed(_: void, self: *DiffEditorInput) anyerror!void {
        self.detachSideListeners();
        self.base.dispose();
    }

    // The terminal swaps in-place rather than replacing the composite input.
    // Rebind the primary side's dirty event and capabilities with the models.
    pub fn setSides(self: *DiffEditorInput, original: *EditorInput, modified: *EditorInput) !void {
        try self.setSidesWithName(original, modified, self.labels.preferred_name);
    }

    pub fn setSidesWithName(self: *DiffEditorInput, original: *EditorInput, modified: *EditorInput, name: ?[]const u8) !void {
        const next = try Labels.computeLabels(self.allocator, name, self.labels.preferred_description, original, modified);
        var previous = self.labels;
        defer previous.storage.deinit();
        self.labels = next;
        self.applyLabels();
        const previous_dirty = self.base.isDirty();
        self.detachSideListeners();
        self.original = original;
        self.modified = modified;
        self.base.editor_id = commonEditorId(original, modified);
        try self.registerSideListeners();
        try onSideCapabilities({}, self);
        if (previous_dirty != self.base.isDirty()) try self.base.fireDirty();
        try self.base.fireLabel();
    }

    pub fn destroy(self: *DiffEditorInput) void {
        self.detachSideListeners();
        self.labels.storage.deinit();
        self.base.deinit();
        self.allocator.destroy(self);
    }

    fn isDirty(base: *const EditorInput) bool {
        const self: *const DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.modified.isDirty();
    }

    fn requestSaveHook(base: *EditorInput, group: editor.GroupIdentifier, completion: ?editor_input.SaveCompletion) !void {
        const self: *DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.modified.requestSave(group, completion);
    }

    fn saveHook(base: *EditorInput, group: editor.GroupIdentifier) anyerror!editor_input.SaveResult {
        const self: *DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.modified.save(group);
    }

    fn revertHook(base: *EditorInput, group: editor.GroupIdentifier) anyerror!void {
        const self: *DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        return self.modified.revert(group);
    }

    fn matchesUntyped(base: *const EditorInput, other: editor.UntypedEditorInput) bool {
        const self: *const DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        const other_primary = other.primary orelse return false;
        const other_secondary = other.secondary orelse return false;
        return self.modified.matches(.{ .untyped = other_primary.* }) and
            self.original.matches(.{ .untyped = other_secondary.* });
    }

    fn matches(base: *EditorInput, other: *EditorInput) bool {
        const self: *DiffEditorInput = @ptrCast(@alignCast(base.impl.?));
        if (base == other) return true;
        // Minecode currently opens text diffs only. The pin also compares
        // forceOpenAsBinary, which is unspecified for both inputs here.
        const other_diff = is(other) orelse return false;
        return self.modified.matches(.{ .input = other_diff.modified }) and
            self.original.matches(.{ .input = other_diff.original });
    }
};

pub fn is(input: *EditorInput) ?*DiffEditorInput {
    if (!std.mem.eql(u8, input.type_id, ID) or input.impl == null) return null;
    return @ptrCast(@alignCast(input.impl.?));
}

pub const DiffEditorSerializer = struct {
    allocator: Allocator,
    registry: *factory_mod.EditorFactoryRegistry,

    pub fn init(allocator: Allocator, registry: *factory_mod.EditorFactoryRegistry) DiffEditorSerializer {
        return .{ .allocator = allocator, .registry = registry };
    }

    pub fn interface(self: *DiffEditorSerializer) factory_mod.IEditorSerializer {
        return .{
            .context = self,
            .canSerialize = canSerialize,
            .serialize = serialize,
            .deserialize = deserialize,
            .discard_deserialized = discardDeserialized,
        };
    }

    fn discardDeserialized(context: *anyopaque, input: *EditorInput) void {
        const self: *DiffEditorSerializer = @ptrCast(@alignCast(context));
        const diff = is(input) orelse return;
        const original = diff.original;
        const modified = diff.modified;
        diff.destroy();
        if (self.registry.getEditorSerializer(original)) |serializer| serializer.discardDeserialized(original);
        if (self.registry.getEditorSerializer(modified)) |serializer| serializer.discardDeserialized(modified);
    }

    fn canSerialize(context: *anyopaque, input: *EditorInput) bool {
        const self: *DiffEditorSerializer = @ptrCast(@alignCast(context));
        const diff = is(input) orelse return false;
        const original_serializer = self.registry.getEditorSerializer(diff.original) orelse return false;
        const modified_serializer = self.registry.getEditorSerializer(diff.modified) orelse return false;
        return original_serializer.canSerialize(original_serializer.context, diff.original) and
            modified_serializer.canSerialize(modified_serializer.context, diff.modified);
    }

    fn serialize(context: *anyopaque, input: *EditorInput, allocator: Allocator) anyerror!?[]const u8 {
        const self: *DiffEditorSerializer = @ptrCast(@alignCast(context));
        const diff = is(input) orelse return null;
        const original_serializer = self.registry.getEditorSerializer(diff.original) orelse return null;
        const modified_serializer = self.registry.getEditorSerializer(diff.modified) orelse return null;
        const original_data = (try original_serializer.serialize(original_serializer.context, diff.original, allocator)) orelse return null;
        defer allocator.free(original_data);
        const modified_data = (try modified_serializer.serialize(modified_serializer.context, diff.modified, allocator)) orelse return null;
        defer allocator.free(modified_data);

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var root = std.json.ObjectMap{};
        const arena = scratch.allocator();
        try root.put(arena, "originalSerialized", .{ .string = original_data });
        try root.put(arena, "modifiedSerialized", .{ .string = modified_data });
        try root.put(arena, "originalTypeId", .{ .string = diff.original.type_id });
        try root.put(arena, "modifiedTypeId", .{ .string = diff.modified.type_id });
        if (diff.labels.preferred_name) |name| try root.put(arena, "name", .{ .string = name });
        if (diff.labels.preferred_description) |description| try root.put(arena, "description", .{ .string = description });
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try std.json.Stringify.value(std.json.Value{ .object = root }, .{}, &out.writer);
        return try out.toOwnedSlice();
    }

    fn deserialize(context: *anyopaque, data: []const u8) anyerror!?*EditorInput {
        const self: *DiffEditorSerializer = @ptrCast(@alignCast(context));
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch return null;
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |object| object,
            else => return null,
        };
        const original_type = stringField(object, "originalTypeId") orelse return null;
        const modified_type = stringField(object, "modifiedTypeId") orelse return null;
        const original_data = stringField(object, "originalSerialized") orelse return null;
        const modified_data = stringField(object, "modifiedSerialized") orelse return null;
        const original_serializer = self.registry.getEditorSerializerByType(original_type) orelse return null;
        const modified_serializer = self.registry.getEditorSerializerByType(modified_type) orelse return null;
        const original = (try original_serializer.deserialize(original_serializer.context, original_data)) orelse return null;
        var adopted = false;
        defer if (!adopted) original_serializer.discardDeserialized(original);
        const modified = (try modified_serializer.deserialize(modified_serializer.context, modified_data)) orelse return null;
        defer if (!adopted) modified_serializer.discardDeserialized(modified);
        const diff = try DiffEditorInput.init(self.allocator, stringField(object, "name"), stringField(object, "description"), original, modified);
        adopted = true;
        return &diff.base;
    }
};

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}
