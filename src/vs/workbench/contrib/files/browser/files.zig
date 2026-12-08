// Port of getResourceForCommand and getMultiSelectedResources from
// src/vs/workbench/contrib/files/browser/files.ts. The terminal Explorer has
// single-selection tree rows; the absent Open Editors view has no selection.
const std = @import("std");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const editor_service = @import("../../../services/editor/common/editorService.zig");
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");
const views = @import("../../../services/views/common/viewsService.zig");
const Sidebar = @import("views/explorerView.zig").Sidebar;
const std_uri = @import("../../../../base/common/stdUri.zig");

pub fn originalResource(input: *EditorInput) ?std.Uri {
    if (@import("../../../common/editor/diffEditorInput.zig").is(input)) |diff| return originalResource(diff.modified);
    if (@import("../../../common/editor/sideBySideEditorInput.zig").is(input)) |side| return originalResource(side.primary);
    const FileInput = @import("editors/fileEditorInputTerminal.zig").FileEditorInput;
    if (std.mem.eql(u8, input.type_id, FileInput.TYPE_ID) and input.impl != null) {
        const file: *FileInput = @ptrCast(@alignCast(input.impl.?));
        return file.document.model.uri();
    }
    const ResourceInput = @import("../../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput;
    if (std.mem.eql(u8, input.type_id, ResourceInput.ID) and input.impl != null) {
        const resource: *ResourceInput = @ptrCast(@alignCast(input.impl.?));
        return resource.document.model.uri();
    }
    const path = input.resource orelse return null;
    if (!std.fs.path.isAbsolute(path)) return null;
    return .{ .scheme = "file", .path = .{ .raw = path } };
}

/// The Explorer's list-focus event identifies the currently focused tree,
/// rather than the last item selected in a now-unfocused view.
fn explorerResource(accessor: Accessor) !?std.Uri {
    const service = try accessor.get(views.views_service_id);
    const sidebar = service.getActiveViewWithId(Sidebar) orelse return null;
    if (!sidebar.list_focus.focused) return null;
    const selected = sidebar.selectedNode() orelse return null;
    return .{ .scheme = "file", .path = .{ .raw = selected.resource } };
}

pub fn getResourceForCommand(accessor: Accessor, explicit: ?std.Uri) !?std.Uri {
    if (explicit) |uri| return uri;
    if (try explorerResource(accessor)) |uri| return uri;
    const editors = try accessor.get(editor_service.editor_service_id);
    return originalResource(editors.activeEditor() orelse return null);
}

/// Returns a caller-owned slice of borrowed resource components. When the
/// command refers to one of the selected editor tabs, put that editor first.
pub fn getMultiSelectedResources(allocator: std.mem.Allocator, accessor: Accessor, explicit: ?std.Uri) ![]std.Uri {
    if (try explorerResource(accessor)) |uri| return allocator.dupe(std.Uri, &.{uri});
    if (explicit) |uri| {
        const groups = try accessor.get(editor_groups.editor_groups_service_id);
        if (groups.activeGroup()) |group| {
            const selection = try group.selectedEditors(allocator);
            defer allocator.free(selection);
            if (selection.len > 1) {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const key = try std_uri.resourceKey(a, uri);
                const main_index = for (selection, 0..) |input, index| {
                    const resource = originalResource(input) orelse continue;
                    const candidate = try std_uri.resourceKey(a, resource);
                    if (std.mem.eql(u8, candidate, key)) break index;
                } else null;
                if (main_index) |index| {
                    var result: std.ArrayList(std.Uri) = .empty;
                    errdefer result.deinit(allocator);
                    try result.append(allocator, uri);
                    for (selection, 0..) |input, i| {
                        if (i == index) continue;
                        if (originalResource(input)) |resource| try result.append(allocator, resource);
                    }
                    return result.toOwnedSlice(allocator);
                }
            }
        }
    }
    if (try getResourceForCommand(accessor, explicit)) |uri| return allocator.dupe(std.Uri, &.{uri});
    return allocator.alloc(std.Uri, 0);
}
