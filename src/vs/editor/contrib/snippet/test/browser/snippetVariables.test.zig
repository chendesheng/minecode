// Port of the RELATIVE_FILEPATH case from
// `src/vs/editor/contrib/snippet/test/browser/snippetVariables.test.ts`.
const std = @import("std");
const variables = @import("../../browser/snippetVariables.zig");
const parser = @import("../../browser/snippetParser.zig");
const label = @import("../../../../../platform/label/common/label.zig");

/// The editor test supplies the label contract directly: a workspace root
/// and the platform `ILabelService` behavior for a resource inside or outside
/// it.
const TestWorkspace = struct {
    root: ?[]const u8 = null,

    fn getUriLabel(context: *anyopaque, allocator: std.mem.Allocator, resource: std.Uri, options: label.LabelOptions) anyerror![]u8 {
        const self: *TestWorkspace = @ptrCast(@alignCast(context));
        const path = switch (resource.path) {
            .raw => |value| value,
            .percent_encoded => |value| value,
        };
        const root = self.root orelse return allocator.dupe(u8, path);
        if (options.noPrefix) {
            const inside = path.len > root.len and std.mem.startsWith(u8, path, root) and
                (path[root.len] == '/' or path[root.len] == '\\');
            if (!inside) return allocator.dupe(u8, path);
            return std.fs.path.relativeAlloc(allocator, ".", null, root, path);
        }
        return std.fs.path.join(allocator, &.{ root, path });
    }

    fn interface(self: *TestWorkspace) label.ILabelService {
        return .{ .context = self, .get_uri_label = getUriLabel };
    }
};

test "snippet variables: RELATIVE_FILEPATH is a workspace label, not a cwd lookup" {
    const a = std.testing.allocator;
    var workspace: TestWorkspace = .{};
    const root = if (@import("builtin").os.tag == .windows) "C:\\foo" else "/foo";
    const path = try std.fs.path.join(a, &.{ root, "files", "text.txt" });
    defer a.free(path);
    const snippet = try parser.TextmateSnippet.init(a);
    defer snippet.deinit();
    const variable = try snippet.newVariable("RELATIVE_FILEPATH");
    var resolver = variables.ModelBasedVariableResolver{ .model_path = path, .label_service = workspace.interface() };
    const absolute = (try resolver.resolve(a, variable)).?;
    defer a.free(absolute);
    try std.testing.expectEqualStrings(path, absolute);
    workspace.root = root;
    const result = (try resolver.resolve(a, variable)).?;
    defer a.free(result);
    const expected = try std.fs.path.join(a, &.{ "files", "text.txt" });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, result);
    const sibling = try std.fmt.allocPrint(a, "{s}-other{s}text.txt", .{ root, std.fs.path.sep_str });
    defer a.free(sibling);
    resolver.model_path = sibling;
    const outside = (try resolver.resolve(a, variable)).?;
    defer a.free(outside);
    try std.testing.expectEqualStrings(sibling, outside);
}
