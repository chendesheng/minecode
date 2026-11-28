// Port of the unnamed untitled model creation contract in
// `src/vs/workbench/services/untitled/common/untitledTextEditorService.ts`.
// The shared text-model resolver owns the actual document and references.
// Untitled save-as, associated file paths and encoding changes remain gaps.
const std = @import("std");
const resolver = @import("../../../../editor/common/services/resolverService.zig");

pub const UntitledTextEditorService = struct {
    next_id: usize = 1,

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
