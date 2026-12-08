// Port of `src/vs/workbench/services/workingCopy/common/workingCopyEditorService.ts`.
//
// Terminal adaptation: the editor service is not injected; callers pass the
// currently open editors to `findEditor`.
const std = @import("std");
const Allocator = std.mem.Allocator;

const working_copy = @import("./workingCopy.zig");
const IWorkingCopy = working_copy.IWorkingCopy;
const WorkingCopyIdentifier = working_copy.WorkingCopyIdentifier;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const WorkingCopyEditorHandler = struct {
    context: *anyopaque,
    handles: *const fn (context: *anyopaque, working_copy_id: WorkingCopyIdentifier) bool,
    is_open: *const fn (context: *anyopaque, working_copy_id: WorkingCopyIdentifier, editor: *EditorInput) bool,
    create_editor: *const fn (context: *anyopaque, working_copy_id: WorkingCopyIdentifier) anyerror!?*EditorInput,
    discard_created: ?*const fn (context: *anyopaque, input: *EditorInput) void = null,
};

pub const WorkingCopyEditorService = struct {
    allocator: Allocator,
    handlers: std.array_list.Managed(*const WorkingCopyEditorHandler),
    on_did_register_handler: Emitter(*const WorkingCopyEditorHandler),

    pub fn init(allocator: Allocator) WorkingCopyEditorService {
        return .{
            .allocator = allocator,
            .handlers = std.array_list.Managed(*const WorkingCopyEditorHandler).init(allocator),
            .on_did_register_handler = Emitter(*const WorkingCopyEditorHandler).init(allocator),
        };
    }

    pub fn deinit(self: *WorkingCopyEditorService) void {
        self.handlers.deinit();
        self.on_did_register_handler.deinit();
    }

    pub fn registerHandler(self: *WorkingCopyEditorService, handler: *const WorkingCopyEditorHandler) !void {
        try self.handlers.append(handler);
        try self.on_did_register_handler.fire(handler);
    }

    pub fn unregisterHandler(self: *WorkingCopyEditorService, handler: *const WorkingCopyEditorHandler) void {
        var index: usize = 0;
        while (index < self.handlers.items.len) : (index += 1) {
            if (self.handlers.items[index] == handler) {
                _ = self.handlers.orderedRemove(index);
                return;
            }
        }
    }

    /// Restore the registered model or reopen it through its editor handler.
    /// Unhandled/failed backups stay on disk for later recovery.
    pub fn restoreBackups(self: *WorkingCopyEditorService, backups: *@import("workingCopyBackupService.zig").WorkingCopyBackupService, copies: *@import("workingCopyService.zig").WorkingCopyService, editors: @import("../../editor/common/editorService.zig").IEditorService) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        for (try backups.identifiers(arena.allocator())) |identifier| {
            self.restoreOne(backups, copies, editors, identifier) catch |err| {
                std.log.warn("Unable to restore working copy backup: {s}", .{@errorName(err)});
            };
        }
    }

    fn restoreOne(self: *WorkingCopyEditorService, backups: *@import("workingCopyBackupService.zig").WorkingCopyBackupService, copies: *@import("workingCopyService.zig").WorkingCopyService, editors: @import("../../editor/common/editorService.zig").IEditorService, identifier: @import("workingCopyBackup.zig").WorkingCopyBackupIdentifier) !void {
        const id: WorkingCopyIdentifier = .{ .resource = identifier.resource, .type_id = identifier.type_id };
        if (copies.get(id)) |copy| {
            if (!copy.getModified()) try copy.restoreBackup(backups.getBackup(identifier) orelse return);
            return;
        }
        for (self.handlers.items) |handler| {
            if (!handler.handles(handler.context, id)) continue;
            const input = (try handler.create_editor(handler.context, id)) orelse continue;
            defer if (handler.discard_created) |discard| discard(handler.context, input);
            try editors.openEditorInput(input, .{ .pinned = true, .force_text = true });
            return;
        }
    }

    /// Returns the first editor that a registered handler reports as open for
    /// the working copy.
    pub fn findEditor(self: *const WorkingCopyEditorService, copy: IWorkingCopy, editors: []const *EditorInput) ?*EditorInput {
        const identifier = WorkingCopyIdentifier{
            .resource = copy.getResource(),
            .type_id = copy.getTypeId(),
        };
        for (editors) |editor| {
            for (self.handlers.items) |handler| {
                if (handler.is_open(handler.context, identifier, editor)) return editor;
            }
        }
        return null;
    }
};

/// Native adapter for file/untitled handlers. Their registered editor
/// serializers resolve the working-copy backup before the pane opens.
pub const SerializerHandler = struct {
    registry: *@import("../../../common/editor/editorFactory.zig").EditorFactoryRegistry,
    working_copy_type: []const u8,
    editor_type: []const u8,
    scheme: []const u8,

    pub fn interface(self: *SerializerHandler) WorkingCopyEditorHandler {
        return .{ .context = self, .handles = handles, .is_open = isOpen, .create_editor = createEditor, .discard_created = discard };
    }

    fn handles(context: *anyopaque, id: WorkingCopyIdentifier) bool {
        const self: *SerializerHandler = @ptrCast(@alignCast(context));
        return std.mem.eql(u8, id.type_id, self.working_copy_type);
    }

    fn isOpen(context: *anyopaque, id: WorkingCopyIdentifier, input: *EditorInput) bool {
        const self: *SerializerHandler = @ptrCast(@alignCast(context));
        if (!handles(context, id) or !std.mem.eql(u8, input.type_id, self.editor_type)) return false;
        const resource = input.resource orelse return false;
        if (std.mem.eql(u8, self.scheme, "file")) return std.mem.eql(u8, resource, id.resource);
        if (!std.mem.startsWith(u8, resource, self.scheme)) return false;
        return resource.len > self.scheme.len and resource[self.scheme.len] == ':' and std.mem.eql(u8, resource[self.scheme.len + 1 ..], id.resource);
    }

    fn createEditor(context: *anyopaque, id: WorkingCopyIdentifier) !?*EditorInput {
        const self: *SerializerHandler = @ptrCast(@alignCast(context));
        const serializer = self.registry.getEditorSerializerByType(self.editor_type) orelse return null;
        return serializer.deserialize(serializer.context, id.resource);
    }

    fn discard(context: *anyopaque, input: *EditorInput) void {
        const self: *SerializerHandler = @ptrCast(@alignCast(context));
        if (self.registry.getEditorSerializerByType(self.editor_type)) |serializer| serializer.discardDeserialized(input);
    }
};
