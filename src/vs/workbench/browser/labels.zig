// Port of the file decoration path in src/vs/workbench/browser/labels.ts.
// A retained terminal resource label owns its URI key in the title arena.
// The cell painter resolves theme colors in place of browser class names.
const std = @import("std");
const decorations = @import("../services/decorations/common/decorations.zig");
const uri = @import("../../base/common/stdUri.zig");

pub const ResourceLabel = struct {
    resource_key: ?[]const u8 = null,
    decoration: ?decorations.IDecorationData = null,

    pub fn setResource(a: std.mem.Allocator, service: decorations.IDecorationsService, resource: std.Uri) !ResourceLabel {
        return .{ .resource_key = try uri.resourceKey(a, resource), .decoration = service.getDecoration(resource) };
    }

    pub fn notifyFileDecorationsChanges(self: *ResourceLabel, key: []const u8, decoration: ?decorations.IDecorationData) bool {
        if (!std.mem.eql(u8, self.resource_key orelse return false, key)) return false;
        self.decoration = decoration;
        return true;
    }

    pub fn render(self: ResourceLabel, colors: bool) decorations.IDecorationData {
        var options = self.decoration orelse return .{};
        if (!colors) options.color = null;
        return options;
    }
};
