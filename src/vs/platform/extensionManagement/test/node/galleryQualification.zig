// Downloaded Open VSX qualification inventory. This is test tooling, not
// product configuration. Release selection uses the production gallery service.
const std = @import("std");
const gallery = @import("../../common/extensionGalleryService.zig");
const product = @import("../../../product/common/product.zig");
const management = @import("../../node/extensionManagementService.zig");
const signature = @import("../../node/extensionSignatureVerificationService.zig");
const scanner = @import("../../common/extensionsScannerService.zig");

pub const targets = [_][]const u8{
    "meta.pyrefly",
    "ms-python.python",
    "ms-python.vscode-python-envs",
    "magicstack.MagicPython",
    "EricSia.pythonsnippets3",
    "redhat.java",
    "vscjava.vscode-java-dependency",
    "vscjava.vscode-maven",
    "vscjava.vscode-java-test",
    "vscjava.vscode-gradle",
    "vscjava.vscode-java-pack",
    "devsense.composer-php-vscode",
    "devsense.phptools-vscode",
    "Shopify.ruby-lsp",
    "golang.Go",
    "llvm-vs-code-extensions.vscode-clangd",
    "Vue.volar",
    "esbenp.prettier-vscode",
    "redhat.vscode-yaml",
    "rust-lang.rust-analyzer",
    "muhammad-sammy.csharp",
    "haskell.haskell",
    "swiftlang.swift-vscode",
    "Elmtooling.elm-ls-vscode",
    "gleam.gleam",
    "christian-kohler.path-intellisense",
    "ionutvmi.path-autocomplete",
};

pub const platforms = [_][]const u8{ "linux-x64", "darwin-arm64", "win32-x64" };

pub const Package = struct {
    identifier: []const u8,
    version: []const u8,
    target_platform: ?[]const u8,
    download: []const u8,
    sha256: ?[]const u8,
    license: ?[]const u8,
    license_url: ?[]const u8 = null,
    dependencies: []const []const u8,
    pack: []const []const u8,
};

pub const Platform = struct {
    platform: []const u8,
    packages: []const Package,
    unavailable: []const []const u8,
};

pub const Lock = struct {
    engine: []const u8,
    platforms: []const Platform,
};

const Manifest = struct {
    license: ?[]const u8 = null,
    extensionDependencies: []const []const u8 = &.{},
    extensionPack: []const []const u8 = &.{},
};

const Capture = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    pages: std.StringHashMapUnmanaged(gallery.Page) = .empty,
    assets: std.StringHashMapUnmanaged(Package) = .empty,

    fn collect(self: *Capture, platform: []const u8, identifier: []const u8, packages: *std.ArrayList(Package), unavailable: *std.ArrayList([]const u8)) anyerror!void {
        for (packages.items) |item| if (std.ascii.eqlIgnoreCase(item.identifier, identifier)) return;
        for (unavailable.items) |id| if (std.ascii.eqlIgnoreCase(id, identifier)) return;
        const a = self.allocator;
        const lower = try std.ascii.allocLowerString(a, identifier);
        const entry = try self.pages.getOrPut(a, lower);
        if (!entry.found_existing) {
            const service: gallery.ExtensionGalleryService = .{ .allocator = a, .io = self.io, .service_url = product.extension_gallery_service_url };
            entry.value_ptr.* = try service.getExtension(lower);
        }
        const selected = for (entry.value_ptr.extensions) |extension| {
            if (extension.selectVersionForTarget(null, false, platform)) |version| break version;
        } else {
            try unavailable.append(a, lower);
            std.debug.print("{s}: no compatible stable release for {s}\n", .{ platform, lower });
            return;
        };
        const url = selected.asset("Microsoft.VisualStudio.Services.VSIXPackage").?;
        const asset = try self.assets.getOrPut(a, url);
        if (!asset.found_existing) {
            const manifest_url = selected.asset("Microsoft.VisualStudio.Code.Manifest") orelse return error.MissingManifest;
            const manifest_bytes = try gallery.getAsset(a, self.io, manifest_url);
            const manifest = try std.json.parseFromSliceLeaky(Manifest, a, manifest_bytes, .{ .ignore_unknown_fields = true });
            const hash = if (selected.asset("OpenVSX.SHA256")) |sha_url| blk: {
                const raw = try gallery.getAsset(a, self.io, sha_url);
                const value = std.mem.trim(u8, raw, " \t\r\n");
                if (value.len != 64) return error.InvalidChecksum;
                for (value) |ch| if (!std.ascii.isHex(ch)) return error.InvalidChecksum;
                break :blk value;
            } else null;
            asset.value_ptr.* = .{
                .identifier = lower,
                .version = selected.version,
                .target_platform = selected.targetPlatform,
                .download = url,
                .sha256 = hash,
                .license = manifest.license orelse selected.property("OpenVSX.License"),
                .license_url = selected.asset("Microsoft.VisualStudio.Services.Content.License"),
                .dependencies = manifest.extensionDependencies,
                .pack = manifest.extensionPack,
            };
            std.debug.print("{s} {s} ({s})\n", .{ lower, selected.version, selected.targetPlatform orelse "undefined" });
        }
        const package = asset.value_ptr.*;
        try packages.append(a, package);
        for (package.dependencies) |id| try self.collect(platform, id, packages, unavailable);
        for (package.pack) |id| try self.collect(platform, id, packages, unavailable);
    }
};

pub fn capture(allocator: std.mem.Allocator, io: std.Io) !Lock {
    // The caller supplies a single arena owning the inventory and all metadata.
    var collector: Capture = .{ .allocator = allocator, .io = io };
    const results = try allocator.alloc(Platform, platforms.len);
    for (platforms, results) |platform, *result| {
        var packages: std.ArrayList(Package) = .empty;
        var unavailable: std.ArrayList([]const u8) = .empty;
        for (targets) |id| try collector.collect(platform, id, &packages, &unavailable);
        result.* = .{ .platform = platform, .packages = packages.items, .unavailable = unavailable.items };
    }
    return .{ .engine = product.extension_engine_version, .platforms = results };
}

pub fn loadLock(allocator: std.mem.Allocator) !std.json.Parsed(Lock) {
    return std.json.parseFromSlice(Lock, allocator, @embedFile("open-vsx-lock.json"), .{});
}

pub fn findPlatform(lock: Lock, target: []const u8) ?Platform {
    for (lock.platforms) |platform| if (std.mem.eql(u8, platform.platform, target)) return platform;
    return null;
}

pub fn findPackage(platform: Platform, id: []const u8) ?Package {
    for (platform.packages) |package| if (std.ascii.eqlIgnoreCase(package.identifier, id)) return package;
    return null;
}

const LockedSource = struct {
    platform: Platform,

    fn resolve(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io, id: []const u8, _: bool) !?management.Package {
        const self: *LockedSource = @ptrCast(@alignCast(context));
        const package = findPackage(self.platform, id) orelse {
            for (self.platform.unavailable) |unavailable| if (std.ascii.eqlIgnoreCase(unavailable, id)) return null;
            return error.UnlockedDependency;
        };
        const bytes = try download(allocator, io, package);
        errdefer allocator.free(bytes);
        const version = try allocator.dupe(u8, package.version);
        errdefer allocator.free(version);
        return .{ .bytes = bytes, .version = version, .target_platform = if (package.target_platform) |target| try allocator.dupe(u8, target) else null };
    }

    fn verify(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, identifier: []const u8, version: []const u8, target: ?[]const u8, bytes: []const u8) !void {
        const self: *LockedSource = @ptrCast(@alignCast(context));
        const package = findPackage(self.platform, identifier) orelse return error.UnlockedDependency;
        if (!std.mem.eql(u8, package.version, version)) return error.VersionMismatch;
        if (!std.mem.eql(u8, package.target_platform orelse "", target orelse "")) return error.PlatformMismatch;
        try verifyHash(package, bytes);
        const normalized = if (target) |value| if (std.mem.eql(u8, value, "universal") or std.mem.eql(u8, value, "undefined")) null else value else null;
        // Follow the normal explicit gallery install policy: unsigned
        // packages are permitted, but any invalid signature is fatal.
        const result = try signature.verify(allocator, io, dir, product.extension_gallery_service_url, identifier, version, normalized, bytes);
        std.debug.print("{s} {s}: signature {s}\n", .{ identifier, version, @tagName(result) });
    }

    fn interface(self: *LockedSource) management.PackageSource {
        return .{ .context = self, .resolve = resolve, .verify = verify };
    }
};

fn verifyHash(package: Package, bytes: []const u8) !void {
    const hash = package.sha256 orelse return error.UnlockedChecksum;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.ascii.eqlIgnoreCase(hash, &hex)) return error.PackageChecksumMismatch;
}

fn download(allocator: std.mem.Allocator, io: std.Io, package: Package) ![]u8 {
    const bytes = try gallery.downloadPackage(allocator, io, package.download);
    errdefer allocator.free(bytes);
    try verifyHash(package, bytes);
    return bytes;
}

pub fn install(allocator: std.mem.Allocator, io: std.Io, platform: Platform, location: []const u8, system_location: ?[]const u8, id: []const u8) !void {
    const package = findPackage(platform, id) orelse return error.TargetUnavailable;
    const bytes = try download(allocator, io, package);
    defer allocator.free(bytes);
    var source: LockedSource = .{ .platform = platform };
    try management.installGalleryPackageWithSource(allocator, io, location, system_location, bytes, package.identifier, package.version, source.interface(), false, true, package.target_platform, null, false);
}

/// Verify the complete selected dependency closure and no unexpected versions.
/// Optional unavailable packs stay visible in the lock, not silently removed.
pub fn verifyInventory(platform: Platform, inventory: scanner.ScanResult, id: []const u8, visited: *std.StringHashMapUnmanaged(void), allocator: std.mem.Allocator) anyerror!void {
    const locked = findPackage(platform, id) orelse return error.UnlockedDependency;
    const discovered = inventory.find(id) orelse return error.MissingInstalledExtension;
    if (discovered.isBuiltin()) return;
    if (!std.mem.eql(u8, locked.version, discovered.version)) return error.VersionMismatch;
    const entry = try visited.getOrPut(allocator, locked.identifier);
    if (entry.found_existing) return;
    for (locked.dependencies) |dependency| {
        if (inventory.find(dependency)) |installed| if (installed.isBuiltin()) continue;
        try verifyInventory(platform, inventory, dependency, visited, allocator);
    }
    for (locked.pack) |member| {
        if (inventory.find(member)) |installed| if (installed.isBuiltin()) continue;
        if (findPackage(platform, member) != null) {
            try verifyInventory(platform, inventory, member, visited, allocator);
        } else {
            if (inventory.find(member) != null) return error.UnexpectedInstalledExtension;
            std.debug.print("{s}: unavailable optional pack member {s}\n", .{ id, member });
        }
    }
}
