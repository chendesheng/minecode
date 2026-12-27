// Port of getResourceForCommand and getMultiSelectedResources from
// src/vs/workbench/contrib/files/browser/files.ts. Explorer multi-selection is
// read through the open Explorer view's focus/selection contract.
const std = @import("std");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const editor_service = @import("../../../services/editor/common/editorService.zig");
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");
const views = @import("../../../services/views/common/viewsService.zig");
const workspace = @import("../../../services/workspaces/common/workspaceContextService.zig");
const Sidebar = @import("views/explorerView.zig").Sidebar;
const std_uri = @import("../../../../base/common/stdUri.zig");

pub fn originalResource(input: *EditorInput) ?std.Uri {
    return @import("../../../common/editor.zig").EditorResourceAccessor.getOriginalUri(input, .{ .support_side_by_side = .PRIMARY });
}

fn activeExplorer(accessor: Accessor) !?*Sidebar {
    const service = try accessor.get(views.views_service_id);
    const sidebar = service.getActiveViewWithId(Sidebar) orelse service.getViewWithId(Sidebar) orelse return null;
    if (!sidebar.list_focus.focused) return null;
    return sidebar;
}

fn explorerResources(allocator: std.mem.Allocator, accessor: Accessor, respect_multi_selection: bool) !?[]std.Uri {
    const sidebar = try activeExplorer(accessor) orelse return null;
    const items = try sidebar.getContext(allocator, respect_multi_selection);
    defer allocator.free(items);
    if (items.len == 0) return null;
    const result = try allocator.alloc(std.Uri, items.len);
    for (items, result) |item, *uri| {
        uri.* = .{ .scheme = "file", .path = .{ .raw = item.resource } };
    }
    return result;
}

/// The Explorer's list-focus event identifies the currently focused tree,
/// rather than the last item selected in a now-unfocused view.
fn explorerResource(accessor: Accessor) !?std.Uri {
    var arena = std.heap.ArenaAllocator.init((try accessor.get(workspace.workspace_context_service_id)).allocator);
    defer arena.deinit();
    const resources = try explorerResources(arena.allocator(), accessor, false) orelse return null;
    return resources[0];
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
    if (try explorerResources(allocator, accessor, true)) |resources| return resources;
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
