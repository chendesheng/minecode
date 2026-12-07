// Port of `src/vs/platform/undoRedo/common/undoRedo.ts`.
//
// The platform owns the element contracts and the undo/redo service; the
// editor owns the concrete edit-stack implementations. Elements are heap
// values behind function-pointer callbacks, so the service never depends on an
// editor type. Unlike the TypeScript original, ownership is explicit: pushing
// transfers the element to the service, which invokes `dispose_fn` exactly
// once, and `split_fn` transfers freshly allocated per-resource elements back
// to the service.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const Uri = std.Uri;
pub const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;

pub const UndoRedoElementType = enum(u8) {
    resource,
    workspace,
};

/// Origin of the implementation, independent of the resource/workspace
/// scope. Editor edit-stack elements opt in when constructing their handles.
pub const UndoRedoElementKind = enum { generic, text_model_edit };

/// Port of `IResourceUndoRedoElement`. The resource is borrowed from the
/// concrete element and stays valid for the element's lifetime.
pub const IResourceUndoRedoElement = struct {
    kind: UndoRedoElementKind = .generic,
    context: *anyopaque,
    resource: Uri,
    label: []const u8,
    code: []const u8,
    confirm_before_undo: bool = false,
    undo_fn: *const fn (*anyopaque) anyerror!void,
    redo_fn: *const fn (*anyopaque) anyerror!void,
    dispose_fn: *const fn (*anyopaque) void,

    pub fn undo(self: @This()) !void {
        try self.undo_fn(self.context);
    }
    pub fn redo(self: @This()) !void {
        try self.redo_fn(self.context);
    }
    pub fn dispose(self: @This()) void {
        self.dispose_fn(self.context);
    }
};

/// Port of `IWorkspaceUndoRedoElement`. A workspace operation need not be a
/// text-model edit (file operations are one such producer). `split_fn`
/// allocates the returned elements with the supplied allocator; the service
/// takes ownership of every returned element handle.
pub const IWorkspaceUndoRedoElement = struct {
    kind: UndoRedoElementKind = .generic,
    context: *anyopaque,
    resources: []const Uri,
    label: []const u8,
    code: []const u8,
    confirm_before_undo: bool = false,
    undo_fn: *const fn (*anyopaque) anyerror!void,
    redo_fn: *const fn (*anyopaque) anyerror!void,
    dispose_fn: *const fn (*anyopaque) void,
    split_fn: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]IResourceUndoRedoElement = null,
    prepare_fn: ?*const fn (*anyopaque, PrepareUndoRedoListener) anyerror!?IDisposable = null,
    /// Zig ownership adaptation for `ModelUndoRedoParticipant.dispose`: drop
    /// the preparation delegate owned by `context`.
    detach_prepare_fn: ?*const fn (*anyopaque, *anyopaque) void = null,

    pub fn undo(self: @This()) !void {
        try self.undo_fn(self.context);
    }
    pub fn redo(self: @This()) !void {
        try self.redo_fn(self.context);
    }
    pub fn dispose(self: @This()) void {
        self.dispose_fn(self.context);
    }
    pub fn canSplit(self: @This()) bool {
        return self.split_fn != null;
    }
    pub fn split(self: @This(), allocator: std.mem.Allocator) ![]IResourceUndoRedoElement {
        return (self.split_fn orelse return error.WorkspaceElementCannotSplit)(self.context, allocator);
    }
    pub fn prepareUndoRedo(self: @This(), listener: PrepareUndoRedoListener) !?IDisposable {
        return (self.prepare_fn orelse return null)(self.context, listener);
    }
    pub fn detachPrepareDelegate(self: @This(), delegate: *anyopaque) void {
        if (self.detach_prepare_fn) |detach| detach(self.context, delegate);
    }
};

pub const IUndoRedoElement = union(UndoRedoElementType) {
    resource: IResourceUndoRedoElement,
    workspace: IWorkspaceUndoRedoElement,

    pub fn label(self: IUndoRedoElement) []const u8 {
        return switch (self) {
            .resource => |element| element.label,
            .workspace => |element| element.label,
        };
    }

    pub fn code(self: IUndoRedoElement) []const u8 {
        return switch (self) {
            .resource => |element| element.code,
            .workspace => |element| element.code,
        };
    }

    pub fn confirmBeforeUndo(self: IUndoRedoElement) bool {
        return switch (self) {
            .resource => |element| element.confirm_before_undo,
            .workspace => |element| element.confirm_before_undo,
        };
    }

    pub fn undo(self: IUndoRedoElement) !void {
        switch (self) {
            .resource => |element| try element.undo(),
            .workspace => |element| try element.undo(),
        }
    }

    pub fn redo(self: IUndoRedoElement) !void {
        switch (self) {
            .resource => |element| try element.redo(),
            .workspace => |element| try element.redo(),
        }
    }

    pub fn dispose(self: IUndoRedoElement) void {
        switch (self) {
            .resource => |element| element.dispose(),
            .workspace => |element| element.dispose(),
        }
    }

    pub fn resources(self: IUndoRedoElement, buffer: *[1]Uri) []const Uri {
        return switch (self) {
            .resource => |element| blk: {
                buffer.* = .{element.resource};
                break :blk buffer[0..1];
            },
            .workspace => |element| element.resources,
        };
    }

    pub fn canSplit(self: IUndoRedoElement) bool {
        return switch (self) {
            .resource => false,
            .workspace => |element| element.canSplit(),
        };
    }

    pub fn splitWorkspace(self: IUndoRedoElement, allocator: std.mem.Allocator) ![]IResourceUndoRedoElement {
        return switch (self) {
            .resource => error.WorkspaceElementCannotSplit,
            .workspace => |element| element.split(allocator),
        };
    }

    pub fn canPrepareUndoRedo(self: IUndoRedoElement) bool {
        return switch (self) {
            .resource => false,
            .workspace => |element| element.prepare_fn != null,
        };
    }

    pub fn prepareUndoRedo(self: IUndoRedoElement, listener: PrepareUndoRedoListener) !?IDisposable {
        return switch (self) {
            .resource => null,
            .workspace => |element| element.prepareUndoRedo(listener),
        };
    }

    pub fn detachPrepareDelegate(self: IUndoRedoElement, delegate: *anyopaque) void {
        switch (self) {
            .resource => {},
            .workspace => |element| element.detachPrepareDelegate(delegate),
        }
    }
};

/// A caller-owned workspace element for non-text operations (for example a
/// bulk file edit). The element is normally allocated with its own arena and
/// freed by `dispose_fn`.
pub const WorkspaceUndoRedoElement = struct {
    context: *anyopaque,
    resources: []const Uri,
    label: []const u8,
    code: []const u8,
    confirm_before_undo: bool = false,
    undo_fn: *const fn (*anyopaque) anyerror!void,
    redo_fn: *const fn (*anyopaque) anyerror!void,
    dispose_fn: *const fn (*anyopaque) void,

    pub fn interface(self: WorkspaceUndoRedoElement) IWorkspaceUndoRedoElement {
        return .{
            .context = self.context,
            .resources = self.resources,
            .label = self.label,
            .code = self.code,
            .confirm_before_undo = self.confirm_before_undo,
            .undo_fn = self.undo_fn,
            .redo_fn = self.redo_fn,
            .dispose_fn = self.dispose_fn,
        };
    }
};

pub const ResourceEditStackSnapshot = struct {
    allocator: Allocator,
    resource: Uri,
    elements: std.ArrayList(u64),

    pub fn deinit(self: *ResourceEditStackSnapshot) void {
        self.elements.deinit(self.allocator);
    }
};

pub const UndoRedoGroup = struct {
    var _ID: u64 = 1;

    id: u64,
    order: u64,

    pub fn init() UndoRedoGroup {
        const group = UndoRedoGroup{
            .id = _ID,
            .order = 1,
        };
        _ID += 1;
        return group;
    }

    pub fn nextOrder(self: *UndoRedoGroup) u64 {
        if (self.id == 0) {
            return 0;
        }
        defer {
            self.order += 1;
        }
        return self.order;
    }

    pub const None = UndoRedoGroup{ .id = 0, .order = 0 };
};

pub const PastFutureElements = struct {
    past: []const *const IUndoRedoElement,
    future: []const *const IUndoRedoElement,

    pub fn deinit(self: *PastFutureElements, allocator: std.mem.Allocator) void {
        allocator.free(self.past);
        allocator.free(self.future);
    }
};

pub const UndoRedoSource = struct {
    var _ID: u64 = 1;

    id: u64,
    order: u64,

    pub fn init() UndoRedoSource {
        const source = UndoRedoSource{
            .id = _ID,
            .order = 1,
        };
        _ID += 1;
        return source;
    }

    pub fn nextOrder(self: *UndoRedoSource) u64 {
        if (self.id == 0) {
            return 0;
        }
        const order = self.order;
        defer {
            self.order += 1;
        }
        return order;
    }

    pub const None = UndoRedoSource{ .id = 0, .order = 0 };
};

pub const UndoRedoSourceOrUri = union(enum) {
    source: UndoRedoSource,
    uri: Uri,
    str: []const u8,
};

pub const UriComparisonKeyComputer = struct {
    getComparisonKey: *const fn (self: *const UriComparisonKeyComputer, uri: Uri) []const u8,

    pub fn eql(self: *const UriComparisonKeyComputer, other: *const UriComparisonKeyComputer) bool {
        return self.getComparisonKey == other.getComparisonKey;
    }
};

/// A preparation callback transfers ownership of the model references (or
/// another cleanup) to the undo operation, which must dispose them on
/// successful execution, verification failure or cancellation.
pub const PrepareUndoRedoListener = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, IDisposable) void,
};

test "IUndoRedoElement: resources and disposal dispatch" {
    const Probe = struct {
        disposed: usize = 0,
        fn undo(_: *anyopaque) !void {}
        fn redo(_: *anyopaque) !void {}
        fn dispose(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.disposed += 1;
        }
        fn split(_: *anyopaque, _: std.mem.Allocator) ![]IResourceUndoRedoElement {
            return &.{};
        }
    };
    var probe: Probe = .{};
    const first = try Uri.parse("file:///first.txt");
    const element = IUndoRedoElement{ .workspace = .{
        .context = &probe,
        .resources = &.{first},
        .label = "Workspace edit",
        .code = "test",
        .undo_fn = Probe.undo,
        .redo_fn = Probe.redo,
        .dispose_fn = Probe.dispose,
        .split_fn = Probe.split,
    } };
    var buffer: [1]Uri = undefined;
    try std.testing.expectEqual(@as(usize, 1), element.resources(&buffer).len);
    try std.testing.expect(element.canSplit());
    element.dispose();
    try std.testing.expectEqual(@as(usize, 1), probe.disposed);
}
