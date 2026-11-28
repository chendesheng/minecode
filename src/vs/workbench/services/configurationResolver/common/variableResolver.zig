// Port of the workspace-folder variable subset of
// `src/vs/workbench/services/configurationResolver/common/variableResolver.ts`.
// Other interactive/environment/configuration variables remain separate.
const std = @import("std");
const variables = @import("../../../../platform/configuration/common/configurationVariables.zig");

pub const Folder = struct { path: []const u8, name: []const u8 };

pub fn resolveWorkspaceVariables(a: std.mem.Allocator, text: []const u8, folder: Folder, folders: []const Folder) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var offset: usize = 0;
    while (offset < text.len) {
        if (variables.parseConfigurationVariable(text, offset)) |parsed| {
            const variable = parsed.replacement;
            const is_path = std.mem.eql(u8, variable.name, "workspaceFolder") or std.mem.eql(u8, variable.name, "workspaceRoot") or std.mem.eql(u8, variable.name, "cwd");
            const is_basename = std.mem.eql(u8, variable.name, "workspaceFolderBasename") or std.mem.eql(u8, variable.name, "workspaceRootFolderName");
            const replacement: []const u8 = if (is_path or is_basename) blk: {
                const selected = if (variable.arg) |name| find: {
                    for (folders) |candidate| if (std.mem.eql(u8, candidate.name, name)) break :find candidate;
                    return error.UnknownWorkspaceFolder;
                } else folder;
                break :blk if (is_path) selected.path else std.fs.path.basename(selected.path);
            } else if (std.mem.eql(u8, variable.name, "pathSeparator") or std.mem.eql(u8, variable.name, "/"))
                std.fs.path.sep_str
            else
                return error.UnsupportedTaskVariable;
            try result.appendSlice(a, replacement);
            offset = parsed.end + 1;
        } else {
            try result.append(a, text[offset]);
            offset += 1;
        }
    }
    return result.toOwnedSlice(a);
}
