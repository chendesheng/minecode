// Port of the folder configuration paths in
// `src/vs/workbench/services/configuration/common/configuration.ts`.
// Minecode uses its product directory for folder-scoped workbench files.
const std = @import("std");
pub const folder_config_folder_name = @import("../../../../platform/product/common/product.zig").data_folder_name;
pub const settings_file_name = "settings.json";

pub fn folderConfigPath(allocator: std.mem.Allocator, folder: []const u8, file_name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ folder, folder_config_folder_name, file_name });
}

pub fn folderSettingsPath(allocator: std.mem.Allocator, folder: []const u8) ![]u8 {
    return folderConfigPath(allocator, folder, settings_file_name);
}
