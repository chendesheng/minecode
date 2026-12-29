// Port of the view keys in `src/vs/workbench/common/contextkeys.ts`.
// Dynamic key names are returned to the caller as owned UTF-8 strings.
const std = @import("std");

/// The resource context in an editor group and its tab menu uses the
/// primary input, even when the original side of a diff has text focus.
pub const ResourceContextKey = struct {
    pub fn scheme(input: ?*@import("editor/editorInput.zig").EditorInput) ?[]const u8 {
        const accessor = @import("editor.zig").EditorResourceAccessor;
        const uri = accessor.getOriginalUri(input, .{ .support_side_by_side = .PRIMARY }) orelse return null;
        return uri.scheme;
    }

    /// Upstream `ResourceContextKey.Extension`: the POSIX extension of the
    /// primary resource path, including the leading dot (`".svg"`).
    pub fn extname(input: ?*@import("editor/editorInput.zig").EditorInput) ?[]const u8 {
        const value = input orelse return null;
        const accessor = @import("editor.zig").EditorResourceAccessor;
        if (accessor.getOriginalUri(value, .{ .support_side_by_side = .PRIMARY })) |uri| return extnameFromUri(uri);
        // A path-only input (such as a relative image CLI argument) still has
        // an extension even though `EditorResourceAccessor` only resolves
        // absolute paths and URIs.
        const resource = value.resource orelse return null;
        if (@import("../services/editor/common/editorResolverService.zig").resourceScheme(resource) != null) {
            const uri = std.Uri.parse(resource) catch return extnamePath(resource);
            return extnameFromUri(uri);
        }
        return extnamePath(resource);
    }

    pub fn extnameFromUri(uri: std.Uri) []const u8 {
        return extnamePath(uriPath(uri));
    }

    pub fn extnamePath(path: []const u8) []const u8 {
        return @import("../../base/common/uri.zig").extnamePath(path);
    }

    pub fn uriPath(uri: std.Uri) []const u8 {
        return switch (uri.path) {
            .raw => |value| value,
            .percent_encoded => |value| value,
        };
    }
};

pub const ActiveEditorGroupEmptyContext = "activeEditorGroupEmpty";
pub const FocusedViewContext = "focusedView";

pub fn getVisbileViewContextKey(allocator: std.mem.Allocator, view_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "view.{s}.visible", .{view_id});
}
