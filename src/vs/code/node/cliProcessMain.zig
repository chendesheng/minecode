// Port of the headless command composition in
// `src/vs/code/node/cliProcessMain.ts` for the extension-management subset.
//
// Upstream constructs an instantiation-service graph (file service, profiles,
// gallery, scanner, management, telemetry). Minecode's scanner and installer
// are direct owners, so this file composes them explicitly and keeps the same
// command precedence and per-command exit behavior. The `--profile` selection
// is limited to the default profile; named profiles are not ported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("../../platform/environment/common/argv.zig");
const cli = @import("./cli.zig");
const extension_cli = @import("../../platform/extensionManagement/common/extensionManagementCLI.zig");
const gallery = @import("../../platform/extensionManagement/common/extensionGalleryService.zig");
const util = @import("../../platform/extensionManagement/common/extensionManagementUtil.zig");
const scanner = @import("../../platform/extensionManagement/common/extensionsScannerService.zig");

const WriterOutput = struct {
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,

    fn info(context: *anyopaque, message: []const u8) void {
        const self: *WriterOutput = @ptrCast(@alignCast(context));
        self.stdout.print("{s}\n", .{message}) catch {};
    }

    fn errorMessage(context: *anyopaque, message: []const u8) void {
        const self: *WriterOutput = @ptrCast(@alignCast(context));
        self.stderr.print("{s}\n", .{message}) catch {};
    }

    fn api(self: *WriterOutput) extension_cli.Output {
        return .{
            .context = self,
            .info_fn = info,
            .error_fn = errorMessage,
        };
    }
};

/// Production gallery adapter: query the configured Open VSX service, choose a
/// compatible release channel, and download the VSIX bytes.
const ProductionGallery = struct {
    service_url: []const u8,
    io: std.Io,

    fn resolve(context: *anyopaque, allocator: Allocator, io: std.Io, identifier: []const u8, exact_version: ?[]const u8, prefer_prerelease: bool) anyerror!?extension_cli.GalleryPackage {
        const self: *ProductionGallery = @ptrCast(@alignCast(context));
        const service: gallery.ExtensionGalleryService = .{
            .allocator = allocator,
            .io = io,
            .service_url = self.service_url,
        };
        var page = try service.getExtension(identifier);
        defer page.deinit();
        for (page.extensions) |entry| {
            const id = try util.getGalleryExtensionId(allocator, entry.publisher.publisherName, entry.extensionName);
            defer allocator.free(id);
            if (!util.areSameExtensions(id, identifier)) continue;
            const version = entry.selectVersion(exact_version, prefer_prerelease) orelse continue;
            const package_url = version.asset("Microsoft.VisualStudio.Services.VSIXPackage") orelse continue;
            const bytes = try gallery.downloadPackage(allocator, io, package_url);
            errdefer allocator.free(bytes);
            const version_copy = try allocator.dupe(u8, version.version);
            errdefer allocator.free(version_copy);
            const target = if (version.targetPlatform) |platform| try allocator.dupe(u8, platform) else null;
            errdefer if (target) |value| allocator.free(value);
            const uuid = if (entry.extensionId) |value| try allocator.dupe(u8, value) else null;
            return .{
                .bytes = bytes,
                .version = version_copy,
                .target_platform = target,
                .uuid = uuid,
                .pre_release = version.isPreRelease(),
            };
        }
        return null;
    }

    fn api(self: *ProductionGallery) extension_cli.Gallery {
        return .{ .context = self, .resolve = resolve };
    }
};

fn locateExtensions(allocator: Allocator, io: std.Io, args: *const common.NativeParsedArgs, environment: cli.Environment, streams: cli.Streams) !u8 {
    const user_location = environment.extensions_dir orelse {
        try streams.stderr.print("Extension management is unavailable without a user extensions directory.\n", .{});
        return 1;
    };
    var inventory = try scanner.scanAllExtensions(allocator, io, environment.system_extensions_dir, user_location);
    defer inventory.deinit(allocator);
    for (args.locate_extension.?) |wanted| {
        for (inventory.all) |extension| {
            if (!util.areSameExtensions(extension.identifier, wanted)) continue;
            try streams.stdout.print("{s}\n", .{extension.location});
            break;
        }
    }
    return 0;
}

/// Port of `cliProcessMain.main` for extension management. Returns the process
/// exit status; the CLI itself has already written the per-command messages.
pub fn run(
    allocator: Allocator,
    io: std.Io,
    args: *const common.NativeParsedArgs,
    environment: cli.Environment,
    streams: cli.Streams,
) !u8 {
    if (args.profile) |name| {
        if (!std.mem.eql(u8, name, "default")) {
            try streams.stderr.print("Profile '{s}' not found.\n", .{name});
            return 1;
        }
    }
    if (args.install_source != null) {
        try streams.stderr.print("--install-source is not supported by Minecode.\n", .{});
        return 1;
    }
    if (args.locate_extension != null) {
        return locateExtensions(allocator, io, args, environment, streams);
    }

    const user_location = environment.extensions_dir orelse {
        try streams.stderr.print("Extension management is unavailable without a user extensions directory.\n", .{});
        return 1;
    };
    var output = WriterOutput{ .stdout = streams.stdout, .stderr = streams.stderr };
    var production_gallery = ProductionGallery{ .service_url = environment.gallery_url, .io = io };
    var command = extension_cli.ExtensionManagementCLI{
        .allocator = allocator,
        .io = io,
        .location = .{ .user = user_location, .system = environment.system_extensions_dir },
        .output = output.api(),
        .gallery = production_gallery.api(),
    };

    const result = if (args.list_extensions)
        command.listExtensions(args.show_versions, args.category)
    else if (args.install_extension != null or args.install_builtin_extension != null)
        command.installExtensions(
            args.install_extension orelse &.{},
            args.install_builtin_extension orelse &.{},
            .{ .pre_release = args.pre_release, .force = args.force, .git_args = args.git_arg orelse &.{}, .npm_script = args.npm_script },
        )
    else if (args.uninstall_extension != null)
        command.uninstallExtensions(args.uninstall_extension.?, args.force)
    else if (args.update_extensions)
        command.updateExtensions()
    else
        return 0;

    result catch {
        return 1;
    };
    return 0;
}
