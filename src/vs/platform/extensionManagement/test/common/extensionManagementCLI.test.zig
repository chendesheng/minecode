// Tests for the headless extension-management command behavior ported from
// `src/vs/platform/extensionManagement/common/extensionManagementCLI.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extension_cli = @import("../../common/extensionManagementCLI.zig");
const scanner = @import("../../common/extensionsScannerService.zig");
const util = @import("../../common/extensionManagementUtil.zig");

const use_id = "Make sure you use the full extension ID, including the publisher, e.g.: ms-dotnettools.csharp";

/// Captures the messages the CLI writes. The callbacks cannot fail, so
/// allocation failures abort the test.
const Capture = struct {
    allocator: Allocator,
    info: std.array_list.Managed([]u8),
    errors: std.array_list.Managed([]u8),
    traces: std.array_list.Managed([]u8),

    fn init(allocator: Allocator) Capture {
        return .{
            .allocator = allocator,
            .info = .init(allocator),
            .errors = .init(allocator),
            .traces = .init(allocator),
        };
    }

    fn deinit(self: *Capture) void {
        self.clear();
        self.info.deinit();
        self.errors.deinit();
        self.traces.deinit();
    }

    fn clear(self: *Capture) void {
        self.freeMessages(&self.info);
        self.freeMessages(&self.errors);
        self.freeMessages(&self.traces);
    }

    fn freeMessages(self: *Capture, list: *std.array_list.Managed([]u8)) void {
        for (list.items) |message| self.allocator.free(message);
        list.clearRetainingCapacity();
    }

    fn output(self: *Capture) extension_cli.Output {
        return .{
            .context = self,
            .info_fn = infoFn,
            .error_fn = errorFn,
            .trace_fn = traceFn,
        };
    }

    fn infoFn(context: *anyopaque, message: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.record(&self.info, message) catch @panic("out of memory recording CLI output");
    }

    fn errorFn(context: *anyopaque, message: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.record(&self.errors, message) catch @panic("out of memory recording CLI output");
    }

    fn traceFn(context: *anyopaque, message: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.record(&self.traces, message) catch @panic("out of memory recording CLI output");
    }

    fn record(self: *Capture, list: *std.array_list.Managed([]u8), message: []const u8) !void {
        try list.append(try self.allocator.dupe(u8, message));
    }

    fn expectInfoExact(self: *Capture, expected: []const u8) !void {
        for (self.info.items) |message| {
            if (std.mem.eql(u8, message, expected)) return;
        }
        dumpMessages("info", expected, self.info.items);
        return error.TestExpectedInfoMessage;
    }

    fn expectNoInfo(self: *Capture, unexpected: []const u8) !void {
        for (self.info.items) |message| {
            if (std.mem.eql(u8, message, unexpected)) {
                dumpMessages("info containing unexpected message", unexpected, self.info.items);
                return error.TestUnexpectedInfoMessage;
            }
        }
    }

    fn expectErrorExact(self: *Capture, expected: []const u8) !void {
        for (self.errors.items) |message| {
            if (std.mem.eql(u8, message, expected)) return;
        }
        dumpMessages("error", expected, self.errors.items);
        return error.TestExpectedErrorMessage;
    }

    fn expectTraceExact(self: *Capture, expected: []const u8) !void {
        for (self.traces.items) |message| {
            if (std.mem.eql(u8, message, expected)) return;
        }
        dumpMessages("trace", expected, self.traces.items);
        return error.TestExpectedTraceMessage;
    }

    fn expectInfoSequence(self: *Capture, expected: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, self.info.items.len);
        for (expected, self.info.items) |expected_message, actual_message| {
            try std.testing.expectEqualStrings(expected_message, actual_message);
        }
    }

    fn dumpMessages(label: []const u8, expected: []const u8, messages: []const []u8) void {
        std.debug.print("missing {s} message: {s}\nrecorded messages:\n", .{ label, expected });
        for (messages) |message| std.debug.print("  {s}\n", .{message});
    }
};

const GalleryEntry = struct {
    id: []const u8,
    version: []const u8,
    bytes: []const u8,
};

/// Deterministic gallery: versions are selected like `GalleryExtension.selectVersion`
/// (newest compatible, prereleases only when preferred, exact never falls back).
const FakeGallery = struct {
    entries: []const GalleryEntry,

    fn interface(self: *FakeGallery) extension_cli.Gallery {
        return .{ .context = self, .resolve = resolve };
    }

    fn resolve(
        context: *anyopaque,
        allocator: Allocator,
        io: std.Io,
        identifier: []const u8,
        exact_version: ?[]const u8,
        prefer_prerelease: bool,
    ) anyerror!?extension_cli.GalleryPackage {
        _ = io;
        const self: *FakeGallery = @ptrCast(@alignCast(context));
        var best: ?*const GalleryEntry = null;
        for (self.entries) |*entry| {
            if (!std.ascii.eqlIgnoreCase(entry.id, identifier)) continue;
            if (exact_version) |version| {
                if (!std.mem.eql(u8, version, entry.version)) continue;
            } else if (!prefer_prerelease and isPrereleaseVersion(entry.version)) {
                continue;
            }
            if (best) |previous| {
                if (util.compareExtensionVersions(entry.version, previous.version) != .gt) continue;
            }
            best = entry;
        }
        const selected = best orelse return null;
        const bytes = try allocator.dupe(u8, selected.bytes);
        errdefer allocator.free(bytes);
        return .{
            .bytes = bytes,
            .version = try allocator.dupe(u8, selected.version),
            .pre_release = isPrereleaseVersion(selected.version),
        };
    }
};

const example_packages = [_]GalleryEntry{
    .{ .id = "pub.example", .version = "1.0.0", .bytes = @embedFile("../node/fixture.vsix") },
    .{ .id = "pub.example", .version = "1.1.0", .bytes = @embedFile("../node/fixture-example-1.1.0.vsix") },
    .{ .id = "pub.example", .version = "2.0.0", .bytes = @embedFile("../node/fixture-example-2.0.0.vsix") },
    .{ .id = "pub.example", .version = "2.1.0-pre.1", .bytes = @embedFile("../node/fixture-example-2.1.0-pre.1.vsix") },
};

fn isPrereleaseVersion(version: []const u8) bool {
    return std.mem.indexOfScalar(u8, version, '-') != null;
}

fn tempRoot(tmp: *std.testing.TmpDir, io: std.Io, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    const length = try tmp.dir.realPath(io, buffer);
    return buffer[0..length];
}

fn makeDir(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
}

fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn writeExtension(io: std.Io, root: []const u8, name: []const u8, manifest: []const u8) !void {
    const allocator = std.testing.allocator;
    const directory = try std.fs.path.join(allocator, &.{ root, name });
    defer allocator.free(directory);
    try makeDir(io, directory);
    const path = try std.fs.path.join(allocator, &.{ directory, "package.json" });
    defer allocator.free(path);
    try writeFile(io, path, manifest);
}

const aaa_1_0_0 =
    \\{"name":"aaa","publisher":"pub","version":"1.0.0","categories":["Themes"],"engines":{"vscode":"^1.0.0"}}
;

const aaa_0_9_0 =
    \\{"name":"aaa","publisher":"pub","version":"0.9.0","categories":["Other"],"engines":{"vscode":"^1.0.0"}}
;

const zzz_1_0_0 =
    \\{"name":"zzz","publisher":"pub","version":"1.0.0","categories":["Other"],"engines":{"vscode":"^1.0.0"}}
;

test "ExtensionManagementCLI: installs a local VSIX, lists it and uninstalls it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);

    const vsix = try std.fs.path.join(allocator, &.{ root, "fixture.vsix" });
    defer allocator.free(vsix);
    try writeFile(io, vsix, @embedFile("../node/fixture.vsix"));

    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), null);

    try command.installExtensions(&.{vsix}, &.{}, .{});
    try capture.expectInfoExact("Installing extensions...");
    try capture.expectInfoExact("Extension 'fixture.vsix' was successfully installed.");

    try command.listExtensions(true, null);
    try capture.expectInfoExact("pub.example@1.0.0");

    try command.uninstallExtensions(&.{"pub.example"}, false);
    try capture.expectInfoExact("Uninstalling pub.example...");
    try capture.expectInfoExact("Extension 'pub.example' was successfully uninstalled!");

    capture.clear();
    try command.listExtensions(false, null);
    try std.testing.expectEqual(@as(usize, 0), capture.info.items.len);
}

test "ExtensionManagementCLI: lists sorted and deduplicated ids with versions and filters categories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);
    try makeDir(io, user);
    try writeExtension(io, user, "pub.zzz-1.0.0", zzz_1_0_0);
    try writeExtension(io, user, "pub.aaa-1.0.0", aaa_1_0_0);
    try writeExtension(io, user, "pub.aaa-0.9.0", aaa_0_9_0);

    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), null);

    // The merged inventory keeps the newest version of pub.aaa and sorts by
    // identifier.
    try command.listExtensions(false, null);
    try capture.expectInfoSequence(&.{ "pub.aaa", "pub.zzz" });

    capture.clear();
    try command.listExtensions(true, null);
    try capture.expectInfoSequence(&.{ "pub.aaa@1.0.0", "pub.zzz@1.0.0" });

    capture.clear();
    try command.listExtensions(false, "themes");
    try capture.expectInfoSequence(&.{"pub.aaa"});

    capture.clear();
    try command.listExtensions(false, "OTHER");
    try capture.expectInfoSequence(&.{"pub.zzz"});

    capture.clear();
    try command.listExtensions(false, "");
    try std.testing.expectEqual(@as(usize, 21), capture.info.items.len);
    try std.testing.expectEqualStrings("Possible Categories: ", capture.info.items[0]);
    try std.testing.expectEqualStrings("ai", capture.info.items[1]);
    try std.testing.expectEqualStrings("data science", capture.info.items[4]);
    try std.testing.expectEqualStrings("other", capture.info.items[20]);

    capture.clear();
    try command.listExtensions(false, "NotACategory");
    try capture.expectInfoSequence(&.{"Invalid category please enter a valid category. To list valid categories run --category without a category specified"});
}

test "ExtensionManagementCLI: installs an exact gallery version" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);

    var gallery: FakeGallery = .{ .entries = &example_packages };
    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), gallery.interface());

    try command.installExtensions(&.{"PUB.Example@1.1.0"}, &.{}, .{});
    try capture.expectInfoExact("Installing extensions...");
    try capture.expectInfoExact("Installing extension 'pub.example' v1.1.0...");
    try capture.expectInfoExact("Extension 'pub.example' v1.1.0 was successfully installed.");

    try command.listExtensions(true, null);
    try capture.expectInfoExact("pub.example@1.1.0");
}

test "ExtensionManagementCLI: installs the prerelease channel for @prerelease and --pre-release" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var gallery: FakeGallery = .{ .entries = &example_packages };

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try tempRoot(&tmp, io, &buffer);
        const user = try std.fs.path.join(allocator, &.{ root, "user" });
        defer allocator.free(user);

        var capture = Capture.init(allocator);
        defer capture.deinit();
        var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), gallery.interface());

        try command.installExtensions(&.{"pub.example@prerelease"}, &.{}, .{});
        try capture.expectInfoExact("Installing extension 'pub.example'...");
        try capture.expectInfoExact("Extension 'pub.example' v2.1.0-pre.1 was successfully installed.");

        // Without --force a plain id reports the installed version and skips.
        try command.installExtensions(&.{"pub.example"}, &.{}, .{});
        try capture.expectInfoExact("Extension 'pub.example' v2.1.0-pre.1 is already installed. Use '--force' option to update to latest version or provide '@<version>' to install a specific version, for example: 'pub.example@1.2.3'.");

        try command.installExtensions(&.{"pub.example@2.1.0-pre.1"}, &.{}, .{});
        try capture.expectInfoExact("Extension 'pub.example@2.1.0-pre.1' is already installed.");
    }

    {
        // A fresh profile installs the preferred prerelease with --pre-release.
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try tempRoot(&tmp, io, &buffer);
        const user = try std.fs.path.join(allocator, &.{ root, "user" });
        defer allocator.free(user);

        var capture = Capture.init(allocator);
        defer capture.deinit();
        var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), gallery.interface());

        try command.installExtensions(&.{"pub.example"}, &.{}, .{ .pre_release = true });
        try capture.expectInfoExact("Installing extension 'pub.example'...");
        try capture.expectInfoExact("Extension 'pub.example' v2.1.0-pre.1 was successfully installed.");
    }
}

test "ExtensionManagementCLI: --force updates a gallery extension" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);

    var gallery: FakeGallery = .{ .entries = &example_packages };
    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), gallery.interface());

    try command.installExtensions(&.{"pub.example@1.0.0"}, &.{}, .{});
    try capture.expectInfoExact("Extension 'pub.example' v1.0.0 was successfully installed.");

    try command.installExtensions(&.{"pub.example"}, &.{}, .{ .force = true });
    try capture.expectInfoExact("Updating the extension 'pub.example' to the version 2.0.0");
    try capture.expectInfoExact("Installing extension 'pub.example'...");
    try capture.expectInfoExact("Extension 'pub.example' v2.0.0 was successfully installed.");

    capture.clear();
    try command.listExtensions(true, null);
    try capture.expectInfoSequence(&.{"pub.example@2.0.0"});
}

test "ExtensionManagementCLI: refuses a VSIX downgrade without --force" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);

    const newer = try std.fs.path.join(allocator, &.{ root, "fixture-example-2.0.0.vsix" });
    defer allocator.free(newer);
    try writeFile(io, newer, @embedFile("../node/fixture-example-2.0.0.vsix"));
    const older = try std.fs.path.join(allocator, &.{ root, "fixture-example-0.9.0.vsix" });
    defer allocator.free(older);
    try writeFile(io, older, @embedFile("../node/fixture-example-0.9.0.vsix"));

    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), null);

    try command.installExtensions(&.{newer}, &.{}, .{});
    try capture.expectInfoExact("Extension 'fixture-example-2.0.0.vsix' was successfully installed.");

    try command.installExtensions(&.{older}, &.{}, .{});
    try capture.expectInfoExact("A newer version of extension 'pub.example' v2.0.0 is already installed. Use '--force' option to downgrade to older version.");
    try capture.expectNoInfo("Extension 'fixture-example-0.9.0.vsix' was successfully installed.");

    try command.listExtensions(true, null);
    try capture.expectInfoExact("pub.example@2.0.0");

    try command.installExtensions(&.{older}, &.{}, .{ .force = true });
    try capture.expectInfoExact("Extension 'fixture-example-0.9.0.vsix' was successfully installed.");
    capture.clear();
    try command.listExtensions(true, null);
    try capture.expectInfoSequence(&.{"pub.example@0.9.0"});
}

test "ExtensionManagementCLI: updates installed extensions and reports no updates" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);

    var gallery: FakeGallery = .{ .entries = &example_packages };
    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), gallery.interface());

    try command.installExtensions(&.{"pub.example@1.0.0"}, &.{}, .{});
    capture.clear();

    try command.updateExtensions();
    try capture.expectTraceExact("Fetching latest versions for 1 extensions");
    try capture.expectInfoExact("Updating extensions: pub.example");
    try capture.expectInfoExact("Extension 'pub.example' v2.0.0 was successfully updated.");

    capture.clear();
    try command.listExtensions(true, null);
    try capture.expectInfoSequence(&.{"pub.example@2.0.0"});

    capture.clear();
    try command.updateExtensions();
    try capture.expectInfoSequence(&.{"No extension to update"});
}

test "ExtensionManagementCLI: reports a partial install failure and the failed ids" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);

    var gallery: FakeGallery = .{ .entries = &example_packages };
    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), gallery.interface());

    try std.testing.expectError(error.InstallFailed, command.installExtensions(&.{ "pub.example", "pub.missing" }, &.{}, .{}));
    try capture.expectInfoExact("Installing extension 'pub.example'...");
    try capture.expectInfoExact("Extension 'pub.example' v2.0.0 was successfully installed.");
    const not_found = try std.fmt.allocPrint(allocator, "Extension 'pub.missing' not found.\n{s}", .{use_id});
    defer allocator.free(not_found);
    try capture.expectErrorExact(not_found);
    try capture.expectErrorExact("Failed Installing Extensions: pub.missing");

    capture.clear();
    try command.listExtensions(true, null);
    try capture.expectInfoSequence(&.{"pub.example@2.0.0"});
}

test "ExtensionManagementCLI: uninstall rejects missing, system and user-marked built-in extensions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);
    const system = try std.fs.path.join(allocator, &.{ root, "system" });
    defer allocator.free(system);
    try makeDir(io, user);
    try makeDir(io, system);
    try writeExtension(io, system, "pub.system-1.0.0",
        \\{"name":"system","publisher":"pub","version":"1.0.0","engines":{"vscode":"^1.0.0"}}
    );

    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user, .system = system }, capture.output(), null);

    try std.testing.expectError(error.ExtensionNotInstalled, command.uninstallExtensions(&.{"pub.missing"}, false));
    const not_installed = try std.fmt.allocPrint(allocator, "Extension 'pub.missing' is not installed.\n{s}", .{use_id});
    defer allocator.free(not_installed);
    try capture.expectErrorExact(not_installed);

    capture.clear();
    try command.uninstallExtensions(&.{"pub.system"}, false);
    try capture.expectInfoSequence(&.{"Extension 'pub.system' is a Built-in extension and cannot be uninstalled"});
    // `--list-extensions` only lists user extensions; the system extension is
    // still installed in the full inventory.
    capture.clear();
    try command.listExtensions(false, null);
    try std.testing.expectEqual(@as(usize, 0), capture.info.items.len);
    var system_inventory = try scanner.scanAllExtensions(allocator, io, system, user);
    defer system_inventory.deinit(allocator);
    try std.testing.expect(system_inventory.find("pub.system") != null);

    // A user extension whose profile metadata marks it as built-in needs --force.
    try writeExtension(io, user, "pub.user-1.0.0",
        \\{"name":"user","publisher":"pub","version":"1.0.0","engines":{"vscode":"^1.0.0"}}
    );
    const profile_path = try std.fs.path.join(allocator, &.{ user, "extensions.json" });
    defer allocator.free(profile_path);
    try writeFile(io, profile_path,
        \\[{"identifier":{"id":"pub.user"},"version":"1.0.0","relativeLocation":"pub.user-1.0.0","metadata":{"isBuiltin":true}}]
    );

    capture.clear();
    try command.uninstallExtensions(&.{"pub.user"}, false);
    try capture.expectInfoSequence(&.{"Extension 'pub.user' is marked as a Built-in extension by user. Please use '--force' option to uninstall it."});
    capture.clear();
    try command.listExtensions(false, null);
    try capture.expectInfoExact("pub.user");

    capture.clear();
    try command.uninstallExtensions(&.{"pub.user"}, true);
    try capture.expectInfoExact("Uninstalling pub.user...");
    try capture.expectInfoExact("Extension 'pub.user' was successfully uninstalled!");
    capture.clear();
    try command.listExtensions(false, null);
    try std.testing.expectEqual(@as(usize, 0), capture.info.items.len);
    var final_inventory = try scanner.scanAllExtensions(allocator, io, system, user);
    defer final_inventory.deinit(allocator);
    try std.testing.expect(final_inventory.find("pub.user") == null);
    try std.testing.expect(final_inventory.find("pub.system") != null);
}

test "ExtensionManagementCLI: uninstalls by VSIX path identity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try tempRoot(&tmp, io, &buffer);
    const user = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user);

    const installed = try std.fs.path.join(allocator, &.{ root, "fixture.vsix" });
    defer allocator.free(installed);
    try writeFile(io, installed, @embedFile("../node/fixture.vsix"));
    const identity_source = try std.fs.path.join(allocator, &.{ root, "fixture-example-2.0.0.vsix" });
    defer allocator.free(identity_source);
    try writeFile(io, identity_source, @embedFile("../node/fixture-example-2.0.0.vsix"));

    var capture = Capture.init(allocator);
    defer capture.deinit();
    var command = extension_cli.ExtensionManagementCLI.init(allocator, io, .{ .user = user }, capture.output(), null);

    try command.installExtensions(&.{installed}, &.{}, .{});
    try command.uninstallExtensions(&.{identity_source}, false);
    try capture.expectInfoExact("Uninstalling pub.example...");
    try capture.expectInfoExact("Extension 'pub.example' was successfully uninstalled!");

    capture.clear();
    try command.listExtensions(false, null);
    try std.testing.expectEqual(@as(usize, 0), capture.info.items.len);
}
