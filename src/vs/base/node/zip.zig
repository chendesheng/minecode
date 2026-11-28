// Port of modeFromEntry in src/vs/base/node/zip.ts. Zig's ZIP iterator
// exposes the verified central-directory offset but not external attributes.
const std = @import("std");

pub fn modeFromEntry(reader: *std.Io.File.Reader, entry: std.zip.Iterator.Entry) !std.Io.File.Permissions {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return .default_file;
    try reader.seekTo(entry.header_zip_offset);
    const header = try reader.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
    // Match upstream's ordinary permission bits and 0644 fallback; do not
    // reproduce special setuid/setgid/sticky bits or non-regular file types.
    const mode = header.external_file_attributes >> 16;
    const permissions = if (mode == 0) 0o644 else mode & 0o777;
    return std.Io.File.Permissions.fromMode(@intCast(permissions));
}
