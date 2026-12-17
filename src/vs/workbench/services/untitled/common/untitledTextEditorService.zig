// Port of the unnamed untitled model creation contract in
// `src/vs/workbench/services/untitled/common/untitledTextEditorService.ts`.
// The shared text-model resolver owns the actual document and references.
// Untitled save-as, associated file paths and encoding changes remain gaps.
const std = @import("std");
const resolver = @import("../../../../editor/common/services/resolverService.zig");

pub const UntitledTextEditorService = struct {
    next_id: usize = 1,

    /// Match the unanchored /Untitled-\d+/ test on the decoded URI path.
    pub fn isUntitledWithAssociatedResource(arena: std.mem.Allocator, resource: std.Uri) !bool {
        if (!std.mem.eql(u8, resource.scheme, "untitled")) return false;
        const path = try @import("../../../../base/common/stdUri.zig").path(resource, arena);
        if (path.len <= 1) return false;
        const prefix = "Untitled-";
        var rest = path;
        while (std.mem.indexOf(u8, rest, prefix)) |index| {
            rest = rest[index + prefix.len ..];
            if (rest.len > 0 and std.ascii.isDigit(rest[0])) return false;
        }
        return true;
    }

    pub fn create(self: *UntitledTextEditorService, a: std.mem.Allocator, models: resolver.ITextModelService, value: []const u8, language_id: ?[]const u8) !resolver.ModelReference {
        while (true) {
            const path = try std.fmt.allocPrint(a, "/Untitled-{d}", .{self.next_id});
            defer a.free(path);
            self.next_id += 1;
            const resource: std.Uri = .{ .scheme = "untitled", .path = .{ .raw = path } };
            // A replacement extension host can share the same model service.
            // Never silently reuse an existing untitled document's identity.
            if (models.acquireModelReference(resource)) |existing| {
                var reference = existing;
                reference.dispose();
                continue;
            } else |err| if (err != error.UnableToResolveResource) return err;
            return models.createModelFromText(resource, path, value, language_id orelse "plaintext", false);
        }
    }
};
