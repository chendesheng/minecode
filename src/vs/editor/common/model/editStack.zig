// Port of `src/vs/editor/common/model/editStack.ts`.
//
// The serialized edit stack stores UTF-8 byte lengths and byte offsets, the
// documented port-wide adaptation from UTF-16 code units. The multi-model
// element is ported but no bulk-edit producer exists in this port yet.
const std = @import("std");
const Io = std.Io;
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Uri = std.Uri;
const UriHashMap = @import("../model.zig").UriHashMap;
const TextModel = @import("./textModel.zig").TextModel;
const UndoRedoService = @import("../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const Selection = @import("../core/selection.zig").Selection;
const Position = @import("../core/position.zig").Position;
const EOL = @import("../core/misc/eolCounter.zig").EOL;
const TextChange = @import("../core/textChange.zig").TextChange;
const compressConsecutiveTextChanges = @import("../core/textChange.zig").compressConsecutiveTextChanges;
const String = @import("../../../base/common/strings.zig").String;
const UndoRedoGroup = @import("../../../platform/undoRedo/common/undoRedo.zig").UndoRedoGroup;
const ValidEditOperation = @import("../model.zig").ValidEditOperation;
const undo_redo = @import("../../../platform/undoRedo/common/undoRedo.zig");
const Disposable = undo_redo.IDisposable;
const uriToString = @import("../model.zig").uriToString;
const uri_util = @import("../../../base/common/stdUri.zig");
const TextModelCreationOptions = @import("../model.zig").TextModelCreationOptions;
const LanguageIdCodec = @import("../languages.zig").LanguageIdCodec;
const LanguageService = @import("../services/languageService.zig").LanguageService;
const LanguageConfigurationService = @import("../languages/languageConfigurationRegistry.zig").LanguageConfigurationService;
const ValidAnnotatedEditOperation = @import("../model.zig").ValidAnnotatedEditOperation;
const utils = @import("../../../base/common/utils.zig");
const Pair = utils.Pair;
const toIndexedPair = utils.toIndexedPair;
const fromIndexedPair = utils.fromIndexedPair;
const pair = utils.pair;

pub const EditStackElement = union(enum) {
    single_model: *SingleModelEditStackElement,
    multi_model: *MultiModelEditStackElement,

    /// Recognizes the editor's own elements inside the platform service,
    /// mirroring upstream `isEditStackElement`'s `instanceof` checks.
    pub fn fromPlatform(element: *const undo_redo.IUndoRedoElement) ?EditStackElement {
        return switch (element.*) {
            .resource => |resource_element| if (resource_element.kind == .text_model_edit)
                .{ .single_model = @ptrCast(@alignCast(resource_element.context)) }
            else
                null,
            .workspace => |workspace_element| if (workspace_element.kind == .text_model_edit)
                .{ .multi_model = @ptrCast(@alignCast(workspace_element.context)) }
            else
                null,
        };
    }

    pub fn isEditStackElement(element: *const undo_redo.IUndoRedoElement) bool {
        return fromPlatform(element) != null;
    }

    /// A transferable handle. Pushing it transfers ownership to the service.
    pub fn platform(self: EditStackElement) undo_redo.IUndoRedoElement {
        return switch (self) {
            .single_model => |element| .{ .resource = element.interface() },
            .multi_model => |element| .{ .workspace = element.interface() },
        };
    }

    /// Frees an element that was not transferred to the service.
    pub fn deinit(self: EditStackElement) void {
        switch (self) {
            .single_model => |element| element.destroy(),
            .multi_model => |element| element.destroy(),
        }
    }

    pub fn close(self: EditStackElement) !void {
        switch (self) {
            .single_model => |element| try element.close(),
            .multi_model => |element| element.close(),
        }
    }

    pub fn open(self: EditStackElement) !void {
        switch (self) {
            .single_model => |element| try element.open(),
            .multi_model => {},
        }
    }

    pub fn canAppend(self: EditStackElement, model: *const TextModel) bool {
        return switch (self) {
            .single_model => |element| element.canAppend(model),
            .multi_model => |element| element.canAppend(model),
        };
    }

    pub fn append(self: EditStackElement, model: *const TextModel, textChanges: []const TextChange, afterEOL: EOL, afterVersionId: u32, afterCursorState: ?[]Selection) !void {
        switch (self) {
            .single_model => |element| try element.append(textChanges, afterEOL, afterVersionId, afterCursorState),
            .multi_model => |element| try element.append(model, textChanges, afterEOL, afterVersionId, afterCursorState),
        }
    }

    pub fn matchesResource(self: EditStackElement, resource_uri: Uri) bool {
        return switch (self) {
            .single_model => |element| element.matchesResource(resource_uri),
            .multi_model => |element| element.matchesResource(resource_uri),
        };
    }

    pub fn heapSize(self: EditStackElement, resource_uri: Uri) !usize {
        return switch (self) {
            .single_model => |element| try element.heapSize(),
            .multi_model => |element| try element.heapSize(resource_uri),
        };
    }

    pub fn setModel(self: EditStackElement, model: TextModelOrUri) void {
        switch (self) {
            .single_model => |element| element.setModel(model),
            .multi_model => |element| element.setModel(model),
        }
    }

    pub fn undo(self: EditStackElement) !void {
        switch (self) {
            .single_model => |element| try element.undo(),
            .multi_model => |element| try element.undo(),
        }
    }

    pub fn redo(self: EditStackElement) !void {
        switch (self) {
            .single_model => |element| try element.redo(),
            .multi_model => |element| try element.redo(),
        }
    }

    pub fn toString(self: EditStackElement) !std.ArrayList(u8) {
        return switch (self) {
            .single_model => |element| try element.toString(),
            .multi_model => |element| try element.toString(),
        };
    }

    pub fn label(self: EditStackElement) []const u8 {
        return switch (self) {
            .single_model => |element| element.label,
            .multi_model => |element| element.label,
        };
    }

    pub fn confirmBeforeUndo(self: EditStackElement) bool {
        return switch (self) {
            .single_model => |element| element.confirmBeforeUndo orelse false,
            .multi_model => false,
        };
    }

    pub fn getAllocator(self: EditStackElement) Allocator {
        return switch (self) {
            .single_model => |element| element.allocator,
            .multi_model => |element| element.allocator,
        };
    }

    /// Returns independent heap copies. The caller owns the returned elements
    /// and must `deinit()` every one; mirrors upstream's `split()` contract
    /// while making the ownership explicit.
    pub fn split(self: EditStackElement, allocator: Allocator) ![]EditStackElement {
        var result: ArrayList(EditStackElement) = .empty;
        errdefer {
            for (result.items) |element| element.deinit();
            result.deinit(allocator);
        }
        switch (self) {
            .single_model => |element| {
                const clone = try allocator.create(SingleModelEditStackElement);
                errdefer allocator.destroy(clone);
                clone.* = try element.clone();
                try result.append(allocator, .{ .single_model = clone });
            },
            .multi_model => |element| {
                for (element._editStackElementsArr.items) |*single| {
                    const clone = try allocator.create(SingleModelEditStackElement);
                    errdefer allocator.destroy(clone);
                    clone.* = try single.clone();
                    try result.append(allocator, .{ .single_model = clone });
                }
            },
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn resource(self: EditStackElement) Uri {
        return switch (self) {
            .single_model => |element| element.resource(),
            .multi_model => |element| element.resource(),
        };
    }
};

pub const SingleModelEditStackData = union(enum) {
    unserialized: SingleModelEditStackDataUnserialized,
    serialized: std.ArrayList(u8),

    pub fn deinit(self: *SingleModelEditStackData, allocator: Allocator) void {
        switch (self.*) {
            .unserialized => |*data| data.deinit(),
            .serialized => |*data| data.deinit(allocator),
        }
    }
};

fn dupeSelections(allocator: Allocator, selections: ?[]const Selection) !?[]Selection {
    const source = selections orelse return null;
    if (source.len == 0) return null;
    return try allocator.dupe(Selection, source);
}

fn freeSelections(allocator: Allocator, selections: ?[]Selection) void {
    if (selections) |s| {
        if (s.len > 0) allocator.free(s);
    }
}

fn cloneTextChange(allocator: Allocator, change: TextChange) !TextChange {
    const old_text = try String.dupe(allocator, change.oldText.items);
    errdefer old_text.deinit();
    const new_text = try String.dupe(allocator, change.newText.items);
    errdefer new_text.deinit();

    return TextChange.init(
        change.oldPosition,
        old_text,
        change.newPosition,
        new_text,
    );
}

pub const SingleModelEditStackDataUnserialized = struct {
    beforeVersionId: u32,
    afterVersionId: u32,
    beforeEOL: EOL,
    afterEOL: EOL,
    beforeCursorState: ?[]Selection,
    afterCursorState: ?[]Selection,
    allocator: Allocator,
    changes: ArrayList(TextChange),

    pub fn create(allocator: Allocator, alternativeVersionId: u32, eol: EOL, beforeCursorState: ?[]Selection) !SingleModelEditStackDataUnserialized {
        const before = try dupeSelections(allocator, beforeCursorState);
        errdefer freeSelections(allocator, before);
        const after = try dupeSelections(allocator, beforeCursorState);
        errdefer freeSelections(allocator, after);
        return SingleModelEditStackDataUnserialized{
            .beforeVersionId = alternativeVersionId,
            .afterVersionId = alternativeVersionId,
            .beforeEOL = eol,
            .afterEOL = eol,
            .beforeCursorState = before,
            .afterCursorState = after,
            .allocator = allocator,
            .changes = .empty,
        };
    }

    pub fn deinit(self: *SingleModelEditStackDataUnserialized) void {
        const allocator = self.allocator;
        for (self.changes.items) |*change| {
            change.deinit();
        }
        self.changes.deinit(self.allocator);
        freeSelections(allocator, self.beforeCursorState);
        freeSelections(allocator, self.afterCursorState);
        self.beforeCursorState = null;
        self.afterCursorState = null;
    }

    pub fn clone(self: *const SingleModelEditStackDataUnserialized, allocator: Allocator) !SingleModelEditStackDataUnserialized {
        var changes: ArrayList(TextChange) = .empty;
        errdefer {
            for (changes.items) |*change| change.deinit();
            changes.deinit(allocator);
        }
        for (self.changes.items) |*change| try changes.append(allocator, try cloneTextChange(allocator, change.*));
        return .{
            .beforeVersionId = self.beforeVersionId,
            .afterVersionId = self.afterVersionId,
            .beforeEOL = self.beforeEOL,
            .afterEOL = self.afterEOL,
            .beforeCursorState = try dupeSelections(allocator, self.beforeCursorState),
            .afterCursorState = try dupeSelections(allocator, self.afterCursorState),
            .allocator = allocator,
            .changes = changes,
        };
    }

    pub fn append(self: *SingleModelEditStackDataUnserialized, textChanges: []const TextChange, afterEOL: EOL, afterVersionId: u32, afterCursorState: ?[]Selection) !void {
        if (textChanges.len > 0) {
            if (self.changes.items.len == 0) {
                try self.changes.ensureTotalCapacity(self.allocator, textChanges.len);
                for (textChanges) |change| {
                    self.changes.appendAssumeCapacity(try cloneTextChange(self.allocator, change));
                }
            } else {
                // Consecutive edits use positions relative to different model
                // states. Compress them into one change before serializing the
                // group; replaying the originals as one batch can hit wrong ranges.
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const temp_allocator = arena.allocator();

                var prev = try ArrayList(TextChange).initCapacity(temp_allocator, self.changes.items.len);
                for (self.changes.items) |*change| {
                    prev.appendAssumeCapacity(try cloneTextChange(temp_allocator, change.*));
                }
                var curr = try ArrayList(TextChange).initCapacity(temp_allocator, textChanges.len);
                for (textChanges) |change| {
                    curr.appendAssumeCapacity(try cloneTextChange(temp_allocator, change));
                }

                const compressed = try compressConsecutiveTextChanges(temp_allocator, prev, curr.items);
                var owned = try ArrayList(TextChange).initCapacity(self.allocator, compressed.items.len);
                errdefer {
                    for (owned.items) |*change| change.deinit();
                    owned.deinit(self.allocator);
                }
                for (compressed.items) |*change| {
                    owned.appendAssumeCapacity(try cloneTextChange(self.allocator, change.*));
                }

                for (self.changes.items) |*change| change.deinit();
                self.changes.deinit(self.allocator);
                self.changes = owned;
            }
        }
        const newAfter = try dupeSelections(self.allocator, afterCursorState);
        freeSelections(self.allocator, self.afterCursorState);
        self.afterEOL = afterEOL;
        self.afterVersionId = afterVersionId;
        self.afterCursorState = newAfter;
    }

    pub fn setAfterCursorState(self: *SingleModelEditStackDataUnserialized, selections: ?[]const Selection) !void {
        const newAfter = try dupeSelections(self.allocator, selections);
        freeSelections(self.allocator, self.afterCursorState);
        self.afterCursorState = newAfter;
    }

    pub fn _writeSelectionsSize(selections: ?[]const Selection) usize {
        return 4 + 4 * 4 * (if (selections) |s| s.len else 0);
    }

    pub fn _writeSelections(b: *Io.Writer, selections: ?[]Selection) !void {
        try b.writeInt(u32, if (selections) |s| @intCast(s.len) else 0, .big);
        if (selections) |s| {
            for (s) |selection| {
                try b.writeInt(u32, @intCast(selection.selectionStartLineNumber), .big);
                try b.writeInt(u32, @intCast(selection.selectionStartColumn), .big);
                try b.writeInt(u32, @intCast(selection.positionLineNumber), .big);
                try b.writeInt(u32, @intCast(selection.positionColumn), .big);
            }
        }
    }

    pub fn _readSelections(allocator: Allocator, b: *Io.Reader, dest: *std.ArrayList(Selection)) !void {
        const count = try b.takeInt(u32, .big);
        for (0..count) |_| {
            const selectionStartLineNumber = try b.takeInt(u32, .big);
            const selectionStartColumn = try b.takeInt(u32, .big);
            const positionLineNumber = try b.takeInt(u32, .big);
            const positionColumn = try b.takeInt(u32, .big);
            try dest.append(allocator, Selection.init(
                selectionStartLineNumber,
                selectionStartColumn,
                positionLineNumber,
                positionColumn,
            ));
        }
    }

    pub fn serialize(self: *const SingleModelEditStackDataUnserialized) !std.ArrayList(u8) {
        var necessarySize: usize = ( //
            4 // beforeVersionId
            + 4 // afterVersionId
            + 1 // beforeEOL
            + 1 // afterEOL
            + _writeSelectionsSize(self.beforeCursorState) //
            + _writeSelectionsSize(self.afterCursorState) //
            + 4 // change count
        );
        for (self.changes.items) |change| {
            necessarySize += change.writeSize();
        }

        var b = try std.ArrayList(u8).initCapacity(self.allocator, necessarySize);
        try b.resize(self.allocator, necessarySize);
        var writer = Io.Writer.fixed(b.items);

        try writer.writeInt(u32, self.beforeVersionId, .big);
        try writer.writeInt(u32, self.afterVersionId, .big);
        try writer.writeInt(u8, @backingInt(self.beforeEOL), .big);
        try writer.writeInt(u8, @backingInt(self.afterEOL), .big);
        try _writeSelections(&writer, self.beforeCursorState);
        try _writeSelections(&writer, self.afterCursorState);
        try writer.writeInt(u32, @intCast(self.changes.items.len), .big);
        for (self.changes.items) |change| {
            try change.write(&writer);
        }
        return b;
    }

    pub fn deserialize(allocator: Allocator, source: []const u8) !SingleModelEditStackDataUnserialized {
        var reader = Io.Reader.fixed(source);

        const beforeVersionId = try reader.takeInt(u32, .big);
        const afterVersionId = try reader.takeInt(u32, .big);
        const beforeEOL: EOL = @fromBackingInt(@intCast(try reader.takeInt(u8, .big)));
        const afterEOL: EOL = @fromBackingInt(@intCast(try reader.takeInt(u8, .big)));
        var beforeCursorState: std.ArrayList(Selection) = .empty;
        errdefer beforeCursorState.deinit(allocator);
        try _readSelections(allocator, &reader, &beforeCursorState);
        var afterCursorState: std.ArrayList(Selection) = .empty;
        errdefer afterCursorState.deinit(allocator);
        try _readSelections(allocator, &reader, &afterCursorState);
        const changeCount = try reader.takeInt(u32, .big);
        var changes: ArrayList(TextChange) = .empty;
        errdefer changes.deinit(allocator);
        for (0..changeCount) |_| {
            try TextChange.read(&reader, allocator, &changes);
        }
        const before = try beforeCursorState.toOwnedSlice(allocator);
        errdefer allocator.free(before);
        const after = try afterCursorState.toOwnedSlice(allocator);
        errdefer allocator.free(after);
        return SingleModelEditStackDataUnserialized{
            .beforeVersionId = beforeVersionId,
            .afterVersionId = afterVersionId,
            .beforeEOL = beforeEOL,
            .afterEOL = afterEOL,
            .beforeCursorState = before,
            .afterCursorState = after,
            .allocator = allocator,
            .changes = changes,
        };
    }
};

test "SingleModelEditStackDataUnserialized" {
    const allocator = std.testing.allocator;
    var data = try SingleModelEditStackDataUnserialized.create(allocator, 1, .LF, null);
    defer data.deinit();
    try data.append(&[_]TextChange{TextChange.init(0, .initBorrowed("a"), 0, .initBorrowed("b"))}, .LF, 2, null);
    var serialized = try data.serialize();
    defer serialized.deinit(allocator);
    var deserialized = try SingleModelEditStackDataUnserialized.deserialize(allocator, serialized.items);
    defer deserialized.deinit();
    try std.testing.expectEqualStrings("a", deserialized.changes.items[0].oldText.items);
    try std.testing.expectEqualStrings("b", deserialized.changes.items[0].newText.items);
}

const TextModelOrUri = union(enum) {
    model: *TextModel,
    uri: Uri,

    pub fn getUri(self: *const TextModelOrUri) Uri {
        switch (self.*) {
            .model => |model| return model.uri(),
            .uri => |uri| return uri,
        }
    }

    pub fn eqlModel(self: *const TextModelOrUri, model: *const TextModel) bool {
        switch (self.*) {
            .model => |m| return m == model,
            .uri => {
                return false;
            },
        }
    }
};

pub const SingleModelEditStackElement = struct {
    model: TextModelOrUri,
    resource_arena: ?std.heap.ArenaAllocator = null,
    retained_resource: ?Uri = null,
    _data: SingleModelEditStackData,
    label: []const u8,
    code: []const u8,
    confirmBeforeUndo: ?bool,
    allocator: Allocator,

    pub fn init(allocator: Allocator, label: []const u8, code: []const u8, model: *TextModel, beforeCursorState: ?[]Selection) !SingleModelEditStackElement {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const owned_uri = try uri_util.clone(arena.allocator(), model.uri());
        const owned_label = try arena.allocator().dupe(u8, label);
        const owned_code = try arena.allocator().dupe(u8, code);
        return SingleModelEditStackElement{
            .allocator = allocator,
            .model = .{ .model = model },
            .resource_arena = arena,
            .retained_resource = owned_uri,
            ._data = SingleModelEditStackData{
                .unserialized = try SingleModelEditStackDataUnserialized.create(
                    allocator,
                    model.getAlternativeVersionId(),
                    model.getEOL(),
                    beforeCursorState,
                ),
            },
            .label = owned_label,
            .code = owned_code,
            .confirmBeforeUndo = null,
        };
    }

    pub fn deinit(self: *SingleModelEditStackElement) void {
        self._data.deinit(self.allocator);
        if (self.resource_arena) |*arena| arena.deinit();
    }

    pub fn clone(self: *const SingleModelEditStackElement) !SingleModelEditStackElement {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const owned_uri = try uri_util.clone(arena.allocator(), self.resource());
        const owned_label = try arena.allocator().dupe(u8, self.label);
        const owned_code = try arena.allocator().dupe(u8, self.code);
        const data: SingleModelEditStackData = switch (self._data) {
            .unserialized => |*data| .{ .unserialized = try data.clone(self.allocator) },
            .serialized => |serialized| blk: {
                var copy: std.ArrayList(u8) = .empty;
                errdefer copy.deinit(self.allocator);
                try copy.appendSlice(self.allocator, serialized.items);
                break :blk .{ .serialized = copy };
            },
        };
        return .{
            .allocator = self.allocator,
            .model = if (self.model == .uri) .{ .uri = owned_uri } else self.model,
            .resource_arena = arena,
            .retained_resource = owned_uri,
            ._data = data,
            .label = owned_label,
            .code = owned_code,
            .confirmBeforeUndo = self.confirmBeforeUndo,
        };
    }

    /// Position in the post-edit document of the change that produced this
    /// stack element. Helix's `goto_last_modification` maps the change end
    /// through the revision; VS Code's edit stack records the change and the
    /// cursor state after it, so prefer the change overlapping that cursor.
    pub fn lastEditPosition(self: *const SingleModelEditStackElement, model: *const TextModel, allocator: Allocator) ?usize {
        switch (self._data) {
            .unserialized => |*data| return lastChangePosition(data, model),
            .serialized => |serialized| {
                var data = SingleModelEditStackDataUnserialized.deserialize(allocator, serialized.items) catch return null;
                defer data.deinit();
                return lastChangePosition(&data, model);
            },
        }
    }

    pub fn toString(self: *const SingleModelEditStackElement) !std.ArrayList(u8) {
        const allocator = self.allocator;
        var data = switch (self._data) {
            .unserialized => |data| data,
            .serialized => |data| try SingleModelEditStackDataUnserialized.deserialize(allocator, data.items),
        };
        defer {
            switch (self._data) {
                .unserialized => {},
                .serialized => data.deinit(),
            }
        }

        var result: std.ArrayList(u8) = .empty;
        for (data.changes.items, 0..) |change, index| {
            const str = try change.toString(allocator);
            defer allocator.free(str);
            try result.appendSlice(allocator, str);
            if (index < data.changes.items.len - 1) {
                try result.appendSlice(allocator, ", ");
            }
        }
        return result;
    }

    pub fn matchesResource(self: *const SingleModelEditStackElement, res: Uri) bool {
        const allocator = self.allocator;
        const own_key = uri_util.resourceKey(allocator, self.resource()) catch return false;
        defer allocator.free(own_key);
        const other = uri_util.resourceKey(allocator, res) catch return false;
        defer allocator.free(other);
        return std.mem.eql(u8, own_key, other);
    }

    pub fn setModel(self: *SingleModelEditStackElement, model: TextModelOrUri) void {
        self.model = if (model == .uri and self.retained_resource != null) .{ .uri = self.retained_resource.? } else model;
    }

    pub fn resource(self: *const SingleModelEditStackElement) Uri {
        return self.retained_resource orelse self.model.getUri();
    }

    pub fn canAppend(self: *const SingleModelEditStackElement, model: *const TextModel) bool {
        return self.model.eqlModel(model) and switch (self._data) {
            .unserialized => true,
            .serialized => false,
        };
    }

    pub fn append(self: *SingleModelEditStackElement, textChanges: []const TextChange, afterEOL: EOL, afterVersionId: u32, afterCursorState: ?[]Selection) !void {
        switch (self._data) {
            .unserialized => |*dat| {
                try dat.append(textChanges, afterEOL, afterVersionId, afterCursorState);
            },
            .serialized => {},
        }
    }

    /// Records the selection the editor should restore on redo after a group
    /// closes. Some modal edits project their final selection after the last
    /// model edit, so the cursor state captured during the edit is stale.
    pub fn setAfterCursorState(self: *SingleModelEditStackElement, selections: ?[]const Selection) !void {
        switch (self._data) {
            .unserialized => |*dat| try dat.setAfterCursorState(selections),
            .serialized => |*data| {
                var dat = try SingleModelEditStackDataUnserialized.deserialize(self.allocator, data.items);
                defer dat.deinit();
                try dat.setAfterCursorState(selections);
                const serialized = try dat.serialize();
                data.deinit(self.allocator);
                self._data = .{ .serialized = serialized };
            },
        }
    }

    pub fn close(self: *SingleModelEditStackElement) !void {
        switch (self._data) {
            .unserialized => |*dat| {
                const serialized = try dat.serialize();
                dat.deinit();
                self._data = .{ .serialized = serialized };
            },
            .serialized => {},
        }
    }

    pub fn open(self: *SingleModelEditStackElement) !void {
        switch (self._data) {
            .serialized => |*data| {
                const allocator = self.allocator;
                const unserialized = try SingleModelEditStackDataUnserialized.deserialize(allocator, data.items);
                data.deinit(allocator);
                self._data = .{ .unserialized = unserialized };
            },
            .unserialized => {},
        }
    }

    pub fn undo(self: *SingleModelEditStackElement) !void {
        switch (self.model) {
            .model => |model| {
                switch (self._data) {
                    .unserialized => |dat| {
                        var data = self._data;
                        defer data.deinit(self.allocator);
                        self._data = .{ .serialized = try dat.serialize() };
                    },
                    .serialized => {},
                }
                var data = try SingleModelEditStackDataUnserialized.deserialize(self.allocator, self._data.serialized.items);
                defer data.deinit();
                try model._applyUndo(data.changes, data.beforeEOL, data.beforeVersionId, data.beforeCursorState);
            },
            .uri => {
                return error.InvalidSingleModelEditStackElement;
            },
        }
    }

    pub fn redo(self: *SingleModelEditStackElement) !void {
        switch (self.model) {
            .model => |model| {
                switch (self._data) {
                    .unserialized => |*dat| {
                        var data = self._data;
                        defer data.deinit(self.allocator);
                        self._data = .{ .serialized = try dat.serialize() };
                    },
                    .serialized => {},
                }
                var data = try SingleModelEditStackDataUnserialized.deserialize(self.allocator, self._data.serialized.items);
                defer data.deinit();
                try model._applyRedo(data.changes, data.afterEOL, data.afterVersionId, data.afterCursorState);
            },
            .uri => {
                return error.InvalidSingleModelEditStackElement;
            },
        }
    }

    pub fn heapSize(self: *const SingleModelEditStackElement) !usize {
        switch (self._data) {
            .unserialized => |*dat| {
                var data = try dat.serialize();
                defer data.deinit(self.allocator);
                return data.items.len + 168; // heap overhead, FIXME: is this the same in zig?
            },
            .serialized => |data| {
                return data.items.len + 168; // heap overhead, FIXME: is this the same in zig?
            },
        }
    }

    pub fn destroy(self: *SingleModelEditStackElement) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    pub fn interface(self: *SingleModelEditStackElement) undo_redo.IResourceUndoRedoElement {
        return .{
            .kind = .text_model_edit,
            .context = self,
            .resource = self.resource(),
            .label = self.label,
            .code = self.code,
            .confirm_before_undo = self.confirmBeforeUndo orelse false,
            .undo_fn = undoCallback,
            .redo_fn = redoCallback,
            .dispose_fn = disposeCallback,
        };
    }

    fn undoCallback(context: *anyopaque) anyerror!void {
        const self: *SingleModelEditStackElement = @ptrCast(@alignCast(context));
        try self.undo();
    }

    fn redoCallback(context: *anyopaque) anyerror!void {
        const self: *SingleModelEditStackElement = @ptrCast(@alignCast(context));
        try self.redo();
    }

    fn disposeCallback(context: *anyopaque) void {
        const self: *SingleModelEditStackElement = @ptrCast(@alignCast(context));
        self.destroy();
    }
};

test "SingleModelEditStackElement" {
    const allocator = std.testing.allocator;
    const text = "Hello, world!";
    var reader = Io.Reader.fixed(text);

    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();

    var codec = try LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var languageService = LanguageService.init(allocator, &codec);
    defer languageService.deinit();
    var languageConfigurationService = try LanguageConfigurationService.init(allocator, &languageService);
    defer languageConfigurationService.deinit();

    var textModel = try TextModel.init(allocator, std.testing.io, &reader, "test", TextModelCreationOptions{
        .tabSize = 4,
        .indentSize = .{ .number = 4 },
        .insertSpaces = true,
        .detectIndentation = true,
        .trimAutoWhitespace = true,
        .defaultEOL = .LF,
        .isForSimpleWidget = false,
        .largeFileOptimizations = false,
        .bracketPairColorizationOptions = .{
            .enabled = false,
            .independentColorPoolPerBracketType = false,
        },
    }, null, &undoRedoService, &languageService, &languageConfigurationService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var element = try SingleModelEditStackElement.init(allocator, "test", "test", textModel, &[_]Selection{});
    defer element.deinit();
    try std.testing.expectEqualStrings("test", element.label);
    try std.testing.expectEqualStrings("test", element.code);
    try std.testing.expectEqual(null, element.confirmBeforeUndo);
    try element.append(&[_]TextChange{TextChange.init(0, .initBorrowed("a"), 0, .initBorrowed("b"))}, .LF, 2, null);
    var str = try element.toString();
    defer str.deinit(allocator);
    try std.testing.expectEqualStrings("(replace@0 \"a\" with \"b\")", str.items);
}

fn lastChangePosition(data: *const SingleModelEditStackDataUnserialized, model: *const TextModel) ?usize {
    if (data.changes.items.len == 0) return null;
    var cursor_offset: ?usize = null;
    if (data.afterCursorState) |selections| {
        if (selections.len > 0) {
            const position = selections[0].getPosition();
            cursor_offset = model.getOffsetAt(Position.init(position.lineNumber, position.column));
        }
    }
    if (cursor_offset) |offset| {
        for (data.changes.items) |*change| {
            if (offset >= change.newPosition and offset <= change.newEnd()) return change.newEnd();
        }
    }
    return data.changes.items[data.changes.items.len - 1].newEnd();
}

pub const MultiModelEditStackElement = struct {
    allocator: Allocator,
    label: []const u8,
    code: []const u8,
    metadata_arena: ?std.heap.ArenaAllocator = null,

    _isOpen: bool,
    _editStackElementsArr: ArrayList(SingleModelEditStackElement),
    _resources: ArrayList(Uri),
    // Points into `_editStackElementsArr`, mirroring upstream's map of the
    // same objects. The array is fixed after `init`.
    _editStackElementsMap: UriHashMap(*SingleModelEditStackElement),
    _delegate: ?UndoRedoDelegate,

    pub fn init(allocator: Allocator, label: []const u8, code: []const u8, editStackElements: []SingleModelEditStackElement) !MultiModelEditStackElement {
        var metadata = std.heap.ArenaAllocator.init(allocator);
        errdefer metadata.deinit();
        const owned_label = try metadata.allocator().dupe(u8, label);
        const owned_code = try metadata.allocator().dupe(u8, code);
        var editStackElementsMap = UriHashMap(*SingleModelEditStackElement).init(allocator);
        errdefer editStackElementsMap.deinit();
        var arr: ArrayList(SingleModelEditStackElement) = .empty;
        errdefer arr.deinit(allocator);
        try arr.appendSlice(allocator, editStackElements);
        var resource_list: ArrayList(Uri) = .empty;
        errdefer resource_list.deinit(allocator);
        try resource_list.ensureTotalCapacity(allocator, arr.items.len);
        for (arr.items) |*item| {
            try editStackElementsMap.put(item.resource(), item);
            resource_list.appendAssumeCapacity(item.resource());
        }
        return MultiModelEditStackElement{
            .allocator = allocator,
            .label = owned_label,
            .code = owned_code,
            .metadata_arena = metadata,
            ._isOpen = true,
            ._editStackElementsArr = arr,
            ._resources = resource_list,
            ._editStackElementsMap = editStackElementsMap,
            ._delegate = null,
        };
    }

    pub fn deinit(self: *MultiModelEditStackElement) void {
        self._resources.deinit(self.allocator);
        self._editStackElementsMap.deinit();
        for (self._editStackElementsArr.items) |*element| {
            element.deinit();
        }
        self._editStackElementsArr.deinit(self.allocator);
        if (self.metadata_arena) |*arena| arena.deinit();
    }

    pub fn setDelegate(self: *MultiModelEditStackElement, delegate: UndoRedoDelegate) void {
        self._delegate = delegate;
    }

    pub fn prepareUndoRedo(self: *MultiModelEditStackElement, listener: undo_redo.PrepareUndoRedoListener) !?Disposable {
        if (self._delegate) |delegate| return delegate.prepareUndoRedo(self, listener);
        listener.complete(listener.context, .none);
        return null;
    }

    pub fn hasPrepareDelegate(self: *const MultiModelEditStackElement) bool {
        return self._delegate != null;
    }

    pub fn clearDelegate(self: *MultiModelEditStackElement, context: *anyopaque) void {
        if (self._delegate) |delegate| if (delegate.context == context) {
            self._delegate = null;
        };
    }

    pub fn getMissingModels(self: *MultiModelEditStackElement) !ArrayList(Uri) {
        var result: ArrayList(Uri) = .empty;
        errdefer result.deinit(self.allocator);
        for (self._editStackElementsArr.items) |editStackElement| {
            switch (editStackElement.model) {
                .model => {},
                .uri => |uri| {
                    try result.append(self.allocator, uri);
                },
            }
        }
        return result;
    }

    pub fn resources(self: *const MultiModelEditStackElement) []const Uri {
        return self._resources.items;
    }

    pub fn matchesResource(self: *const MultiModelEditStackElement, resourceUri: Uri) bool {
        for (self._editStackElementsArr.items) |*element| if (element.matchesResource(resourceUri)) return true;
        return false;
    }

    pub fn setModel(self: *MultiModelEditStackElement, model: TextModelOrUri) void {
        const key = model.getUri();
        for (self._editStackElementsArr.items) |*element| if (element.matchesResource(key)) {
            element.setModel(model);
            return;
        };
    }

    fn findModelElement(self: *const MultiModelEditStackElement, resource_uri: Uri) ?*SingleModelEditStackElement {
        if (self._editStackElementsMap.get(resource_uri)) |element| return element;
        for (self._editStackElementsArr.items) |*element| if (element.matchesResource(resource_uri)) return element;
        return null;
    }

    pub fn canAppend(self: *const MultiModelEditStackElement, model: *const TextModel) bool {
        if (!self._isOpen) {
            return false;
        }
        if (self.findModelElement(model.uri())) |editStackElement| {
            return editStackElement.canAppend(model);
        }
        return false;
    }

    pub fn append(self: *MultiModelEditStackElement, model: *const TextModel, textChanges: []const TextChange, afterEOL: EOL, afterVersionId: u32, afterCursorState: ?[]Selection) !void {
        if (self.findModelElement(model.uri())) |editStackElement| {
            try editStackElement.append(textChanges, afterEOL, afterVersionId, afterCursorState);
        }
    }

    pub fn close(self: *MultiModelEditStackElement) void {
        self._isOpen = false;
    }

    pub fn undo(self: *MultiModelEditStackElement) !void {
        self._isOpen = false;

        for (self._editStackElementsArr.items) |*editStackElement| {
            try editStackElement.undo();
        }
    }

    pub fn redo(self: *MultiModelEditStackElement) !void {
        for (self._editStackElementsArr.items) |*editStackElement| {
            try editStackElement.redo();
        }
    }

    pub fn heapSize(self: *const MultiModelEditStackElement, resourceUri: Uri) !usize {
        if (self.findModelElement(resourceUri)) |editStackElement| {
            return try editStackElement.heapSize();
        }
        return 0;
    }

    pub fn split(self: *const MultiModelEditStackElement) []SingleModelEditStackElement {
        return self._editStackElementsArr.items;
    }

    pub fn toString(self: *MultiModelEditStackElement) !std.ArrayList(u8) {
        const allocator = self.allocator;
        var result: std.ArrayList(u8) = .empty;
        try result.append(allocator, '{');
        for (self._editStackElementsArr.items, 0..) |editStackElement, index| {
            var s = try editStackElement.toString();
            defer s.deinit(allocator);

            var url = try uriToString(editStackElement.resource(), allocator);
            defer url.deinit(allocator);

            try result.appendSlice(allocator, url.items);
            try result.appendSlice(allocator, ": ");
            try result.appendSlice(allocator, s.items);

            if (index < self._editStackElementsArr.items.len - 1) {
                try result.appendSlice(allocator, ", ");
            }
        }
        try result.append(allocator, '}');
        return result;
    }

    pub fn resource(self: *const MultiModelEditStackElement) Uri {
        return self._editStackElementsArr.items[0].resource();
    }

    pub fn destroy(self: *MultiModelEditStackElement) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    pub fn interface(self: *MultiModelEditStackElement) undo_redo.IWorkspaceUndoRedoElement {
        return .{
            .kind = .text_model_edit,
            .context = self,
            .resources = self._resources.items,
            .label = self.label,
            .code = self.code,
            .confirm_before_undo = false,
            .undo_fn = undoCallback,
            .redo_fn = redoCallback,
            .dispose_fn = disposeCallback,
            .split_fn = splitCallback,
            .prepare_fn = prepareCallback,
            .detach_prepare_fn = detachCallback,
        };
    }

    fn undoCallback(context: *anyopaque) anyerror!void {
        const self: *MultiModelEditStackElement = @ptrCast(@alignCast(context));
        try self.undo();
    }

    fn redoCallback(context: *anyopaque) anyerror!void {
        const self: *MultiModelEditStackElement = @ptrCast(@alignCast(context));
        try self.redo();
    }

    fn disposeCallback(context: *anyopaque) void {
        const self: *MultiModelEditStackElement = @ptrCast(@alignCast(context));
        self.destroy();
    }

    fn prepareCallback(context: *anyopaque, listener: undo_redo.PrepareUndoRedoListener) anyerror!?Disposable {
        const self: *MultiModelEditStackElement = @ptrCast(@alignCast(context));
        return self.prepareUndoRedo(listener);
    }

    fn detachCallback(context: *anyopaque, delegate: *anyopaque) void {
        const self: *MultiModelEditStackElement = @ptrCast(@alignCast(context));
        self.clearDelegate(delegate);
    }

    /// Clones every per-model element into independently owned resource
    /// elements for the platform service's workspace split.
    fn splitCallback(context: *anyopaque, allocator: Allocator) anyerror![]undo_redo.IResourceUndoRedoElement {
        const self: *MultiModelEditStackElement = @ptrCast(@alignCast(context));
        const result = try allocator.alloc(undo_redo.IResourceUndoRedoElement, self._editStackElementsArr.items.len);
        errdefer allocator.free(result);
        var created: usize = 0;
        errdefer for (result[0..created]) |element| element.dispose();
        for (self._editStackElementsArr.items, result) |*single, *slot| {
            const clone = try allocator.create(SingleModelEditStackElement);
            errdefer allocator.destroy(clone);
            clone.* = try single.clone();
            slot.* = clone.interface();
            created += 1;
        }
        return result;
    }
};

pub const EditStack = struct {
    _model: *anyopaque,
    _undoRedoService: *UndoRedoService,

    pub fn init(model: *TextModel, undoRedoService: *UndoRedoService) EditStack {
        return EditStack{
            ._model = model,
            ._undoRedoService = undoRedoService,
        };
    }

    pub fn textModel(self: *EditStack) *TextModel {
        return @ptrCast(@alignCast(self._model));
    }

    pub fn pushStackElement(self: *EditStack) void {
        const lastElement = self._undoRedoService.getLastElement(self.textModel().uri()) catch null;
        if (lastElement) |element| {
            if (EditStackElement.fromPlatform(element)) |edit_element| edit_element.close() catch {};
        }
    }

    pub fn setLastAfterCursorState(self: *EditStack, selections: []const Selection) !void {
        const lastElement = try self._undoRedoService.getLastElement(self.textModel().uri()) orelse return;
        const editElement = EditStackElement.fromPlatform(lastElement) orelse return;
        switch (editElement) {
            .single_model => |element| try element.setAfterCursorState(selections),
            .multi_model => {},
        }
    }

    pub fn popStackElement(self: *EditStack) void {
        const lastElement = self._undoRedoService.getLastElement(self.textModel().uri()) catch null;
        if (lastElement) |element| {
            if (EditStackElement.fromPlatform(element)) |edit_element| edit_element.open() catch {};
        }
    }

    pub fn clear(self: *EditStack) void {
        self._undoRedoService.removeElements(self.textModel().uri()) catch {};
    }

    fn _getOrCreateEditStackElement(self: *EditStack, beforeCursorState: ?[]Selection, group: ?*UndoRedoGroup) !EditStackElement {
        if (try self._undoRedoService.getLastElement(self.textModel().uri())) |lastElement| {
            if (EditStackElement.fromPlatform(lastElement)) |element| {
                if (element.canAppend(self.textModel())) {
                    return element;
                }
            }
        }
        const allocator = self.textModel().getAllocator();
        const newElement = try allocator.create(SingleModelEditStackElement);
        errdefer allocator.destroy(newElement);
        newElement.* = try SingleModelEditStackElement.init(allocator, "Typing", "undoredo.textBufferEdit", self.textModel(), beforeCursorState);
        const element = EditStackElement{ .single_model = newElement };
        try self._undoRedoService.pushElement(element.platform(), group, null);
        return element;
    }

    pub fn pushEOL(self: *EditStack, eol: EOL, group: ?*UndoRedoGroup) !void {
        const editStackElement = try self._getOrCreateEditStackElement(null, group);
        try self.textModel().setEOL(eol);
        try editStackElement.append(self.textModel(), &[_]TextChange{}, self.textModel().getEOL(), self.textModel().getAlternativeVersionId(), null);
    }

    pub fn pushEditOperation(self: *EditStack, beforeCursorState: ?[]Selection, editOperations: []ValidAnnotatedEditOperation, cursorStateComputer: ?CursorStateComputer, group: ?*UndoRedoGroup) !?[]Selection {
        var editStackElement = try self._getOrCreateEditStackElement(beforeCursorState, group);
        var inverseEditOperations = (try self.textModel().applyValidatedEdits(editOperations, true)).?;
        defer {
            for (inverseEditOperations.items) |*op| op.deinit();
            inverseEditOperations.deinit(self.textModel().getAllocator());
        }
        const afterCursorState = EditStack._computeCursorState(cursorStateComputer, inverseEditOperations.items);

        var textChangesWithIndex: ArrayList(Pair(*TextChange, usize)) = .empty;
        for (inverseEditOperations.items, 0..) |*op, i| {
            try textChangesWithIndex.append(self.textModel().getAllocator(), pair(&op.textChange, i));
        }
        defer textChangesWithIndex.deinit(self.textModel().getAllocator());
        std.sort.heap(Pair(*TextChange, usize), textChangesWithIndex.items, {}, lessThanTextChangeWithIndex);
        var textChanges = try fromIndexedPair(TextChange, self.textModel().getAllocator(), textChangesWithIndex.items);
        defer textChanges.deinit(self.textModel().getAllocator());

        try editStackElement.append(self.textModel(), textChanges.items, self.textModel().getEOL(), self.textModel().getAlternativeVersionId(), afterCursorState);
        return afterCursorState;
    }

    fn _computeCursorState(cursorStateComputer: ?CursorStateComputer, inverseEditOperations: []ValidEditOperation) ?[]Selection {
        if (cursorStateComputer) |computer| {
            return computer.compute(computer.context, inverseEditOperations);
        }
        return null;
    }
};

// A callback that can compute the cursor state after applying a series of edit operations.
// A callback that can compute the resulting cursors state after some edit operations have been executed.
pub const CursorStateComputer = struct {
    context: *anyopaque,
    compute: *const fn (context: *anyopaque, inverseEditOperations: []ValidEditOperation) ?[]Selection,
};

pub const UndoRedoDelegate = struct {
    context: *anyopaque,
    prepare_fn: *const fn (*anyopaque, *MultiModelEditStackElement, undo_redo.PrepareUndoRedoListener) anyerror!?Disposable,

    pub fn prepareUndoRedo(self: UndoRedoDelegate, element: *MultiModelEditStackElement, listener: undo_redo.PrepareUndoRedoListener) !?Disposable {
        return self.prepare_fn(self.context, element, listener);
    }
};

fn lessThanTextChangeWithIndex(_: void, a: Pair(*TextChange, usize), b: Pair(*TextChange, usize)) bool {
    if (a.first.oldPosition == b.first.oldPosition) {
        return a.second < b.second;
    }
    return a.first.oldPosition < b.first.oldPosition;
}
