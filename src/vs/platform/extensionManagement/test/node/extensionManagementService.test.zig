// Terminal integration coverage for local VSIX publication and removal in
// `src/vs/platform/extensionManagement/node/extensionManagementService.ts`.
const std = @import("std");
const management = @import("../../node/extensionManagementService.zig");

test "ExtensionManagementService: validate, install and uninstall a local VSIX" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const root = path[0..len];
    const fixture = @embedFile("fixture.vsix");
    try std.testing.expectError(error.ExtensionIdentifierMismatch, management.installVSIX(allocator, io, root, fixture, "another.ext", "1.0.0"));
    try management.installVSIX(allocator, io, root, fixture, "pub.example", "1.0.0");
    const readme = try tmp.dir.readFileAlloc(io, "pub.example-1.0.0/README.md", allocator, .unlimited);
    defer allocator.free(readme);
    try std.testing.expectEqualStrings("# Example\n", readme);
    try management.uninstall(allocator, io, root, "PUB.EXAMPLE");
    // The default profile no longer selects it and the user package directory
    // is removed from disk.
    const scanner = @import("../../common/extensionsScannerService.zig");
    var inventory = try scanner.scanAllExtensions(allocator, io, null, root);
    defer inventory.deinit(allocator);
    try std.testing.expect(inventory.find("pub.example") == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "pub.example-1.0.0/README.md", .{}));
}

const Source = struct {
    missing: bool = false,
    depa: usize = 0,
    depb: usize = 0,
    pack: usize = 0,
    optional: usize = 0,

    fn resolve(context: *anyopaque, allocator: std.mem.Allocator, _: std.Io, id: []const u8, _: bool) !?management.Package {
        const self: *Source = @ptrCast(@alignCast(context));
        const bytes = if (std.mem.eql(u8, id, "pub.depa")) blk: {
            self.depa += 1;
            break :blk @embedFile("fixture-depa.vsix");
        } else if (std.mem.eql(u8, id, "pub.depb")) blk: {
            self.depb += 1;
            if (self.missing) return null;
            break :blk @embedFile("fixture-depb.vsix");
        } else if (std.mem.eql(u8, id, "pub.pack")) blk: {
            self.pack += 1;
            break :blk @embedFile("fixture-pack.vsix");
        } else if (std.mem.eql(u8, id, "pub.optional")) {
            self.optional += 1;
            return null;
        } else return error.UnexpectedDependency;
        const data = try allocator.dupe(u8, bytes);
        errdefer allocator.free(data);
        return .{ .bytes = data, .version = try allocator.dupe(u8, "1.0.0") };
    }

    fn interface(self: *Source) management.PackageSource {
        return .{ .context = self, .resolve = resolve };
    }
};

test "ExtensionManagementService: installs dependency diamond, cycle and pack once" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    var source: Source = .{};
    try management.installWithSource(allocator, io, path[0..len], null, @embedFile("fixture-root.vsix"), "pub.root", "1.0.0", source.interface(), false);
    try std.testing.expectEqual(@as(usize, 1), source.depa);
    try std.testing.expectEqual(@as(usize, 1), source.depb);
    try std.testing.expectEqual(@as(usize, 1), source.pack);
    try std.testing.expectEqual(@as(usize, 1), source.optional);
    for ([_][]const u8{ "pub.root-1.0.0", "pub.depa-1.0.0", "pub.depb-1.0.0", "pub.pack-1.0.0" }) |name| _ = try tmp.dir.statFile(io, name, .{});
}

test "ExtensionManagementService: failed required dependency leaves no staged publication" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    var source: Source = .{ .missing = true };
    try std.testing.expectError(error.ExtensionDependencyUnavailable, management.installWithSource(allocator, io, path[0..len], null, @embedFile("fixture-root.vsix"), "pub.root", "1.0.0", source.interface(), false));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "pub.root-1.0.0", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "pub.depa-1.0.0", .{}));
}

test "ExtensionManagementService: dependent removal validates before changing profile" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..len];
    var source: Source = .{};
    try management.installWithSource(allocator, io, root, null, @embedFile("fixture-root.vsix"), "pub.root", "1.0.0", source.interface(), false);
    try std.testing.expectError(error.ExtensionHasDependents, management.uninstall(allocator, io, root, "pub.depa"));
    try management.uninstallMany(allocator, io, root, &.{ "pub.root", "pub.depa", "pub.depb", "pub.pack" });
    const scanner = @import("../../common/extensionsScannerService.zig");
    var inventory = try scanner.scanAllExtensions(allocator, io, null, root);
    defer inventory.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), inventory.all.len);
}

test "ExtensionManagementService: update pinned metadata without reinstalling" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path);
    const root = path[0..length];
    try management.installVSIX(allocator, io, root, @embedFile("fixture.vsix"), "pub.example", "1.0.0");
    const scanner = @import("../../common/extensionsScannerService.zig");
    for ([_]bool{ true, false }) |pinned| {
        try management.updatePinned(allocator, io, root, "PUB.EXAMPLE", pinned);
        var inventory = try scanner.scanAllExtensions(allocator, io, null, root);
        defer inventory.deinit(allocator);
        const extension = inventory.find("pub.example") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("1.0.0", extension.version);
        const metadata = extension.manifest.value.object.get("__metadata").?;
        try std.testing.expectEqual(pinned, metadata.object.get("pinned").?.bool);
        try std.testing.expectEqualStrings("vsix", metadata.object.get("source").?.string);
    }
}

test "ExtensionManagementService: preserves native executable modes from VSIX entries" {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const bytes = try allocator.dupe(u8, @embedFile("fixture.vsix"));
    defer allocator.free(bytes);
    // Turn the README fixture into a Unix executable archive entry without
    // changing the stored data, CRC, package identity, or archive paths.
    const first = std.mem.indexOf(u8, bytes, "PK\x01\x02").?;
    const second = std.mem.indexOfPos(u8, bytes, first + 4, "PK\x01\x02").?;
    const field = second + @offsetOf(std.zip.CentralDirectoryFileHeader, "external_file_attributes");
    std.mem.writeInt(u32, bytes[field..][0..4], @as(u32, 0o100755) << 16, .little);
    try management.installVSIX(allocator, io, root, bytes, "pub.example", "1.0.0");
    const stat = try tmp.dir.statFile(io, "pub.example-1.0.0/README.md", .{});
    try std.testing.expect(stat.permissions.toMode() & 0o100 != 0);
}

test "ExtensionManagementService: select different Git revisions of the same extension version" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..len];
    const fixture = try std.fs.path.join(allocator, &.{ root, "fixture.vsix" });
    defer allocator.free(fixture);
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.vsix", .data = @embedFile("fixture.vsix") });
    const first = "1111111111111111111111111111111111111111";
    const next = "2222222222222222222222222222222222222222";
    for ([_][]const u8{ first, next, next, first }) |revision| {
        try management.installVSIXFileWithRevision(allocator, io, root, null, "", fixture, revision);
        const scanner = @import("../../common/extensionsScannerService.zig");
        var inventory = try scanner.scanAllExtensions(allocator, io, null, root);
        defer inventory.deinit(allocator);
        const selected = inventory.find("pub.example") orelse return error.TestExpectedEqual;
        try std.testing.expect(std.mem.endsWith(u8, selected.location, revision));
    }
}

test "ExtensionManagementService: installs local and Git sources through one command path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..len];
    const fixture = try std.fs.path.join(allocator, &.{ root, "fixture.vsix" });
    defer allocator.free(fixture);
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.vsix", .data = @embedFile("fixture.vsix") });
    try management.installVSIXFileOrRepository(allocator, io, root, null, "", fixture);
    const scanner = @import("../../common/extensionsScannerService.zig");
    var inventory = try scanner.scanAllExtensions(allocator, io, null, root);
    defer inventory.deinit(allocator);
    try std.testing.expect(inventory.find("pub.example") != null);
}

test "ExtensionManagementService: Git install streams clone and packaging output" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const git_package = @import("../../node/gitExtensionPackage.zig");
    for ([_][]const []const u8{ &.{ "git", "--version" }, &.{ "node", "--version" }, &.{ "npm", "--version" } }) |probe| {
        const result = std.process.run(allocator, io, .{ .argv = probe, .stdout_limit = .limited(1024), .stderr_limit = .limited(1024) }) catch return error.SkipZigTest;
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (!result.term.success()) return error.SkipZigTest;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/package.json",
        .data =
        \\{"name":"stream-test","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"scripts":{"package":"node pack.js"}}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/pack.js",
        .data =
        \\const fs = require('node:fs');
        \\console.log('STREAM_OUT_MARKER');
        \\console.error('STREAM_ERR_MARKER');
        \\fs.copyFileSync('fixture.vsix', 'out.vsix');
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/fixture.vsix", .data = @embedFile("fixture.vsix") });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.npmrc", .data = "audit=false\nfund=false\nupdate-notifier=false\noffline=true\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = "node_modules\npackage-lock.json\nout.vsix\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..len];
    const repo = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo);
    const extensions = try std.fs.path.join(allocator, &.{ root, "extensions" });
    defer allocator.free(extensions);
    // Snapshot the fixture before the packaging script copies it, so the new
    // archive is selected by the packager.
    for ([_][]const []const u8{
        &.{ "git", "init" },
        &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "add", "." },
        &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "fixture" },
    }) |argv| {
        const result = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .path = repo } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expect(result.term.success());
    }
    const Sink = struct {
        allocator: std.mem.Allocator,
        output: std.ArrayList(u8) = .empty,
        fn write(context: *anyopaque, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.output.appendSlice(self.allocator, bytes) catch {};
        }
    };
    var sink: Sink = .{ .allocator = allocator };
    defer sink.output.deinit(allocator);
    const package = try git_package.prepareStreaming(allocator, io, extensions, repo, &.{}, null, .{ .context = &sink, .write = Sink.write });
    defer package.deinit(allocator, io);
    try std.testing.expect(std.mem.indexOf(u8, sink.output.items, "STREAM_OUT_MARKER") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.output.items, "STREAM_ERR_MARKER") != null);
    _ = try std.Io.Dir.cwd().statFile(io, package.path, .{});
}
