// Host persistence for the platform secret store.
//
// The desktop product keeps secrets in the OS keychain. The terminal uses one
// `0600` file under the profile's global storage directory (documented in
// `docs/extensions.md`), written atomically so a crash cannot truncate it.
// This adapter is the only terminal-specific part; the store, scoping and
// change events live in `src/vs/platform/secrets/common/secrets.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const secrets = @import("../vs/platform/secrets/common/secrets.zig");

const permissions: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
    std.Io.File.Permissions.fromMode(0o600)
else
    .default_file;

pub const FileSecretBackend = struct {
    allocator: Allocator,
    io: std.Io,
    path: []u8,

    pub fn init(allocator: Allocator, io: std.Io, path: []const u8) !FileSecretBackend {
        return .{ .allocator = allocator, .io = io, .path = try allocator.dupe(u8, path) };
    }

    pub fn deinit(self: *FileSecretBackend) void {
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn backend(self: *FileSecretBackend) secrets.Backend {
        return .{ .context = self, .load = load, .save = save };
    }

    fn load(context: *anyopaque, allocator: Allocator) anyerror!?[]u8 {
        const self: *FileSecretBackend = @ptrCast(@alignCast(context));
        return std.Io.Dir.cwd().readFileAlloc(self.io, self.path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
    }

    fn save(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *FileSecretBackend = @ptrCast(@alignCast(context));
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(self.path)) |directory| try cwd.createDirPath(self.io, directory);
        var atomic = try cwd.createFileAtomic(self.io, self.path, .{ .replace = true, .permissions = permissions });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, bytes);
        try atomic.replace(self.io);
    }
};

test "file secret backend round-trips and keeps the file private" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..length];
    const path = try std.fs.path.join(allocator, &.{ root, "secrets.json" });
    defer allocator.free(path);

    var adapter = try FileSecretBackend.init(allocator, io, path);
    defer adapter.deinit();
    const backend = adapter.backend();

    try std.testing.expect((try backend.load(backend.context, allocator)) == null);
    try backend.save(backend.context, "{\"version\":1,\"entries\":[]}");
    const loaded = (try backend.load(backend.context, allocator)).?;
    defer allocator.free(loaded);
    try std.testing.expectEqualStrings("{\"version\":1,\"entries\":[]}", loaded);

    if (@hasDecl(std.Io.File.Permissions, "fromMode")) {
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
}
