// Port of the text resource input in
// src/vs/workbench/common/editor/textResourceEditorInput.ts.
// Resolved inputs retain the ITextModelService reference; mounted code
// editors retain the same document independently. Writable untitled models
// forward their dirty state through the editor input.
const std = @import("std");
const EditorDocument = @import("../../../editor/common/services/editorDocument.zig").EditorDocument;
const EditorInput = @import("editorInput.zig").EditorInput;
const ModelReference = @import("../../../editor/common/services/resolverService.zig").ModelReference;
const GroupIdentifier = @import("editorInput.zig").GroupIdentifier;
const SaveResult = @import("editorInput.zig").SaveResult;
const resource_key = @import("../../../base/common/stdUri.zig").resourceKey;

pub const TextResourceEditorInput = struct {
    allocator: std.mem.Allocator,
    base: EditorInput,
    document: *EditorDocument,
    model_reference: ?ModelReference = null,
    key: []u8,
    description: []u8,
    preferred_name: ?[]u8 = null,
    refs: usize = 1,
    dirty_listener: ?usize = null,

    pub const ID = "workbench.editors.resourceEditorInput";

    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8, description: []const u8, text: []const u8, resource: std.Uri) !*TextResourceEditorInput {
        const document = try EditorDocument.createFromText(allocator, io, path, text, resource);
        errdefer document.release();
        return initResolved(allocator, document, description, null);
    }

    /// Adopts the acquired reference on every outcome.
    pub fn initFromReference(allocator: std.mem.Allocator, reference: ModelReference, description: []const u8) !*TextResourceEditorInput {
        var owned = reference;
        errdefer owned.dispose();
        const document = reference.object.document orelse return error.UnableToResolveResource;
        return initResolved(allocator, document, description, owned);
    }

    fn initResolved(allocator: std.mem.Allocator, document: *EditorDocument, description: []const u8, reference: ?ModelReference) !*TextResourceEditorInput {
        const key = try resource_key(allocator, document.model.uri());
        errdefer allocator.free(key);
        const label = try allocator.dupe(u8, description);
        errdefer allocator.free(label);
        const self = try allocator.create(TextResourceEditorInput);
        self.* = .{
            .allocator = allocator,
            .base = EditorInput.init(allocator, ID),
            .document = document,
            .model_reference = reference,
            .key = key,
            .description = label,
        };
        self.base.impl = self;
        self.base.editor_id = "default";
        self.base.resource = key;
        self.base.name = std.fs.path.basename(document.path);
        self.base.description = label;
        self.base.save_fn = saveNoop;
        if (reference != null and !reference.?.object.readonly and std.mem.eql(u8, document.model.uri().scheme, "untitled")) {
            errdefer allocator.destroy(self);
            errdefer self.base.deinit();
            self.dirty_listener = try document.on_did_change_dirty.listen(self, dirtyChanged);
            self.base.capabilities = @import("../editor.zig").EditorInputCapabilities.Untitled;
            self.base.dirty = document.isDirty();
            self.base.save_fn = saveUntitled;
            self.base.revert_fn = revertUntitled;
        }
        return self;
    }

    pub fn retain(self: *TextResourceEditorInput) *TextResourceEditorInput {
        self.refs += 1;
        return self;
    }

    pub fn destroy(self: *TextResourceEditorInput) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        if (self.dirty_listener) |id| self.document.on_did_change_dirty.unlisten(id);
        self.base.dispose();
        self.base.deinit();
        if (self.model_reference) |*reference| reference.dispose() else self.document.release();
        self.allocator.free(self.key);
        self.allocator.free(self.description);
        if (self.preferred_name) |name| self.allocator.free(name);
        self.allocator.destroy(self);
    }

    pub fn interface(self: *TextResourceEditorInput) *EditorInput {
        return &self.base;
    }

    pub fn setPreferredName(self: *TextResourceEditorInput, name: []const u8) !void {
        if (std.mem.eql(u8, self.base.getName(), name)) return;
        const owned = try self.allocator.dupe(u8, name);
        const previous = self.preferred_name;
        self.preferred_name = owned;
        self.base.name = owned;
        defer if (previous) |old| self.allocator.free(old);
        try self.base.fireLabel();
    }

    /// A virtual file provider may change the contents at the same URI
    /// (for example Git's index or HEAD). Keep the shared model reference
    /// and emit the normal content change instead of replacing the input.
    pub fn updateContents(self: *TextResourceEditorInput, text: []const u8) !void {
        _ = try self.document.replaceGeneratedContents(text);
    }

    pub fn resolve(self: *TextResourceEditorInput) *EditorDocument {
        return self.document;
    }

    fn dirtyChanged(_: void, self: *TextResourceEditorInput) !void {
        _ = self.retain();
        defer self.destroy();
        try self.base.setDirty(self.document.isDirty());
    }

    fn saveUntitled(_: *EditorInput, _: GroupIdentifier) anyerror!SaveResult {
        return error.UntitledSaveAsUnavailable;
    }

    fn revertUntitled(base: *EditorInput, _: GroupIdentifier) !void {
        const self: *TextResourceEditorInput = @ptrCast(@alignCast(base.impl.?));
        try self.document.applyFileOperationContents("", false);
    }

    fn saveNoop(base: *EditorInput, _: GroupIdentifier) anyerror!SaveResult {
        return base;
    }
};

// Untitled editor identity is serialized independently of its working-copy
// backup. The shared model resolver keeps split editors on the same model.
pub const UntitledSerializer = struct {
    allocator: std.mem.Allocator,
    backups: ?*@import("../../services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService,
    models: @import("../../../editor/common/services/resolverService.zig").ITextModelService = undefined,
    const factory = @import("editorFactory.zig");

    pub fn create(context: *anyopaque, accessor: @import("../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !factory.IEditorSerializer {
        const self: *UntitledSerializer = @ptrCast(@alignCast(context));
        self.models = (try accessor.get(@import("../../../editor/common/services/resolverService.zig").text_model_service_id)).*;
        return self.interface();
    }

    pub fn interface(self: *UntitledSerializer) factory.IEditorSerializer {
        return .{ .context = self, .canSerialize = canSerialize, .serialize = serialize, .deserialize = deserialize, .discard_deserialized = discard };
    }

    fn canSerialize(_: *anyopaque, input: *EditorInput) bool {
        if (!std.mem.eql(u8, input.type_id, TextResourceEditorInput.ID)) return false;
        const resource: *TextResourceEditorInput = @ptrCast(@alignCast(input.impl.?));
        return std.mem.eql(u8, resource.document.model.uri().scheme, "untitled");
    }

    const Serialized = struct { path: []const u8, language: []const u8 = "plaintext" };

    fn serialize(_: *anyopaque, input: *EditorInput, a: std.mem.Allocator) !?[]const u8 {
        const resource: *TextResourceEditorInput = @ptrCast(@alignCast(input.impl.?));
        return try std.json.Stringify.valueAlloc(a, Serialized{ .path = resource.document.path, .language = resource.document.model.getLanguageId() }, .{});
    }

    fn deserialize(context: *anyopaque, data: []const u8) !?*EditorInput {
        const self: *UntitledSerializer = @ptrCast(@alignCast(context));
        // A working-copy editor handler passes the raw untitled path; session
        // restoration additionally carries the language of a clean input.
        const parsed = if (std.mem.startsWith(u8, data, "{")) try std.json.parseFromSlice(Serialized, self.allocator, data, .{}) else null;
        defer if (parsed) |value| value.deinit();
        const state = if (parsed) |value| value.value else Serialized{ .path = data };
        const path = state.path;
        const uri: std.Uri = .{ .scheme = "untitled", .path = .{ .raw = path } };
        const text_model = @import("../../services/textfile/common/textFileEditorModel.zig");
        const existing = self.models.acquireModelReference(uri) catch |err| if (err == error.UnableToResolveResource) null else return err;
        const reference = existing orelse try self.models.createModelFromText(uri, path, "", state.language, false);
        const input = try TextResourceEditorInput.initFromReference(self.allocator, reference, "");
        errdefer input.destroy();
        if (existing == null) {
            if (self.backups) |service| {
                if (service.getBackup(.{ .resource = path, .type_id = text_model.UNTITLED_BACKUP_TYPE })) |backup| try text_model.restoreBackup(input.document, backup);
            }
        }
        return &input.base;
    }

    fn discard(_: *anyopaque, input: *EditorInput) void {
        const resource: *TextResourceEditorInput = @ptrCast(@alignCast(input.impl.?));
        resource.destroy();
    }
};
