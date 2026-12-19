// Port of `src/vs/editor/contrib/gotoSymbol/browser/peek/referencesTree.ts`.
//
// The terminal tree uses the shared `AsyncDataTree`; file groups resolve their
// previews through `ITextModelService` before their children are rendered.
// The DOM row renderers live in `referencesWidget.zig` because the terminal
// tree currently registers one DOM renderer for both row kinds.
const std = @import("std");
const async_tree = @import("../../../../../base/browser/ui/tree/asyncDataTree.zig");
const list = @import("../../../../../base/browser/ui/list/list.zig");
const references_model = @import("../referencesModel.zig");
const ReferencesModel = references_model.ReferencesModel;
const FileReferences = references_model.FileReferences;
const OneReference = references_model.OneReference;
const TreeElement = references_model.TreeElement;
const resolver = @import("../../../../common/services/resolverService.zig");
const uri_util = @import("../../../../../base/common/stdUri.zig");
const lifecycle = @import("../../../../../base/common/lifecycle.zig");

pub const TreeInput = union(enum) {
    model: *ReferencesModel,
    file: *FileReferences,
};

pub const ReferencesTree = async_tree.AsyncDataTree(TreeInput, *TreeElement);
pub const TreeElementData = async_tree.DataElement(TreeInput, *TreeElement);
pub const TreeChildren = async_tree.Children(*TreeElement);

pub const DataSource = struct {
    resolver: ?resolver.ITextModelService = null,

    pub fn interface(self: *DataSource) async_tree.IAsyncDataSource(TreeInput, *TreeElement) {
        return .{
            .context = @ptrCast(self),
            .has_children = hasChildren,
            .get_children = getChildren,
        };
    }

    fn hasChildren(_: *anyopaque, element: *TreeElement) bool {
        return switch (element.*) {
            .file => true,
            .reference => false,
        };
    }

    fn getChildren(context: *anyopaque, element: TreeElementData) TreeChildren {
        const self: *DataSource = @ptrCast(@alignCast(context));
        switch (element) {
            .input => |input| switch (input) {
                .model => |model| return .{ .items = model.group_elements },
                .file => |file| return self.resolveFile(file),
            },
            .item => |item| switch (item.*) {
                .file => |file| return self.resolveFile(file),
                .reference => return .{ .items = &.{} },
            },
        }
    }

    fn resolveFile(self: *DataSource, file: *FileReferences) TreeChildren {
        const service = self.resolver orelse return .{ .items = file.child_elements };
        if (file.ensureResolved(service)) return .{ .items = file.child_elements };
        return .{ .event_pending = .{ .context = @ptrCast(file), .start = startPending } };
    }

    const PendingWaiter = struct {
        completion: async_tree.Completion(*TreeElement),
        core: ?*FileReferences.Waiter = null,
    };

    fn startPending(context: *anyopaque, completion: async_tree.Completion(*TreeElement)) !lifecycle.IDisposable {
        const file: *FileReferences = @ptrCast(@alignCast(context));
        const pending = try file.parent.arena.allocator().create(PendingWaiter);
        pending.* = .{ .completion = completion };
        const core = try file.addWaiter(.{
            .context = @ptrCast(pending),
            .complete = completePending,
        });
        pending.core = core;
        return lifecycle.IDisposable.from(PendingWaiter, pending, disposePending);
    }

    fn completePending(context: *anyopaque, elements: []*TreeElement) void {
        const pending: *PendingWaiter = @ptrCast(@alignCast(context));
        pending.completion.complete(pending.completion.context, .{ .items = elements });
    }

    fn disposePending(pending: *PendingWaiter) void {
        if (pending.core) |core| core.active = false;
    }
};

/// Port of `Delegate`. The terminal row height is one cell.
pub const Delegate = struct {
    pub const file_template_id: usize = 1;
    pub const reference_template_id: usize = 2;

    pub fn getHeight(_: *const Delegate) f64 {
        return 1;
    }

    pub fn getTemplateId(_: *const Delegate, element: *TreeElement) usize {
        return switch (element.*) {
            .file => file_template_id,
            .reference => reference_template_id,
        };
    }
};

/// Port of `StringRepresentationProvider`.
pub const StringRepresentationProvider = struct {
    pub fn getKeyboardNavigationLabel(_: *const StringRepresentationProvider, allocator: std.mem.Allocator, element: *TreeElement) ![]u8 {
        return switch (element.*) {
            .reference => |reference| blk: {
                if (reference.parent.getPreview(reference)) |preview| {
                    if (try preview.preview(allocator, reference.range(), 8)) |value| {
                        const label = value.value;
                        // The preview string is owned by the caller; keep the
                        // same contract as basename for keyboard navigation.
                        break :blk label;
                    }
                }
                const name = try resourceBasename(allocator, reference.uri());
                break :blk name;
            },
            .file => |file| try resourceBasename(allocator, file.uri),
        };
    }
};

/// Port of `IdentityProvider`. The returned string is written into `buffer`.
pub const IdentityProvider = struct {
    pub fn getId(_: *const IdentityProvider, buffer: []u8, element: *TreeElement) ![]const u8 {
        return switch (element.*) {
            .file => |file| file.uri,
            .reference => |reference| std.fmt.bufPrint(buffer, "ref:{d}", .{reference.id}),
        };
    }
};

pub fn resourcePath(allocator: std.mem.Allocator, uri_text: []const u8) ![]u8 {
    const parsed = std.Uri.parse(uri_text) catch return allocator.dupe(u8, uri_text);
    if (!std.mem.eql(u8, parsed.scheme, "file")) return allocator.dupe(u8, uri_text);
    const path = uri_util.fsPath(parsed, allocator) catch return allocator.dupe(u8, uri_text);
    return allocator.dupe(u8, path);
}

pub fn resourceBasename(allocator: std.mem.Allocator, uri_text: []const u8) ![]u8 {
    const path = try resourcePath(allocator, uri_text);
    defer allocator.free(path);
    return allocator.dupe(u8, std.fs.path.basename(path));
}

pub fn resourceDirname(allocator: std.mem.Allocator, uri_text: []const u8) ![]u8 {
    const path = try resourcePath(allocator, uri_text);
    defer allocator.free(path);
    const dir = std.fs.path.dirname(path) orelse return allocator.dupe(u8, "");
    return allocator.dupe(u8, dir);
}

pub fn resourceDirnameUri(allocator: std.mem.Allocator, uri_text: []const u8) ![]u8 {
    return resourceDirname(allocator, uri_text);
}
