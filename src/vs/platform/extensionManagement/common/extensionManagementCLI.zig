// Port of `src/vs/platform/extensionManagement/common/extensionManagementCLI.ts`.
//
// The command behavior, message strings and per-item outcomes follow upstream
// `ExtensionManagementCLI` (`listExtensions`, `installExtensions`,
// `installGalleryExtensions`, `installVSIX`, `validateVSIX`,
// `uninstallExtensions` and `updateExtensions`).
//
// Terminal/headless adaptations:
// - Explicit Git remotes are shallow-cloned and packaged before VSIX install.
// - Upstream writes through an `ILogger` and throws `Error` objects. This port
//   writes every message through the supplied `Output` and returns errors that
//   only communicate the process exit status; the headless entry must not print
//   them again. The CLI-level status errors are `error.InstallFailed`
//   ("Failed Installing Extensions: ..."), `error.ExtensionNotInstalled`
//   ("Extension '...' is not installed.") and `error.UpdateFailed` (one or more
//   update failures). An invalid `--category` value is reported through
//   `Output.info` and returns successfully, matching upstream.
// - The gallery is injected as a `Gallery` package resolver. Upstream queries
//   the gallery service for metadata and then installs the selected extension;
//   Minecode's Open VSX resolver returns the selected package bytes directly.
//   The resolver is also the dependency/pack source of the install transaction
//   (with a no-op signature verifier at this layer, see the wiring plan).
// - The Zig port has no `IExtensionManagementService` interface, so the
//   concrete helpers in `../node/extensionManagementService.zig` are called
//   directly instead of through an injected service.
// - `getInstalled()` is the scanner inventory: `ScanResult.all` is the
//   effective, profile-filtered list and only the default profile is used.
// - The `location` display override, the built-in auto-update product policy,
//   trusted-extension validation, the MCP commands, profile selection and
//   application-scoped install options are not part of the Minecode CLI and are
//   not ported. `builtinExtensions` installs use the same user location because
//   the transaction has no built-in destination; the upstream built-in
//   messages are preserved.
// - Upstream logs a VSIX failure's JavaScript error object; Zig errors have no
//   message, so the error name is formatted instead.
const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const scanner = @import("extensionsScannerService.zig");
const git_package = @import("../node/gitExtensionPackage.zig");
const management = @import("../node/extensionManagementService.zig");
const util = @import("extensionManagementUtil.zig");
const extensions = @import("../../extensions/common/extensions.zig");

const use_id = "Make sure you use the full extension ID, including the publisher, e.g.: ms-dotnettools.csharp";

/// Locations the headless CLI operates on. `user` is the effective user
/// extensions directory (`extensionsPath`); `system` is the optional bundled
/// extensions directory. Only the default profile is supported.
pub const Location = struct {
    user: []const u8,
    system: ?[]const u8 = null,
};

/// Message sink. `info` and `err` map to the streams chosen by the headless
/// entry; `trace` is dropped when no trace callback is supplied.
pub const Output = struct {
    context: *anyopaque,
    info_fn: *const fn (context: *anyopaque, message: []const u8) void,
    error_fn: *const fn (context: *anyopaque, message: []const u8) void,
    trace_fn: ?*const fn (context: *anyopaque, message: []const u8) void = null,

    pub fn info(self: Output, message: []const u8) void {
        self.info_fn(self.context, message);
    }

    /// Zig reserves the `error` keyword, so the error sink method is `err`
    /// (`error_fn` remains the field name).
    pub fn err(self: Output, message: []const u8) void {
        self.error_fn(self.context, message);
    }

    pub fn trace(self: Output, message: []const u8) void {
        if (self.trace_fn) |trace_fn| trace_fn(self.context, message);
    }
};

/// A resolved gallery package. The caller owns every slice; the CLI consumes
/// the package after installing it.
pub const GalleryPackage = struct {
    bytes: []u8,
    version: []u8,
    target_platform: ?[]u8 = null,
    uuid: ?[]u8 = null,
    pre_release: bool = false,

    pub fn deinit(self: GalleryPackage, allocator: Allocator) void {
        allocator.free(self.bytes);
        allocator.free(self.version);
        if (self.target_platform) |target| allocator.free(target);
        if (self.uuid) |uuid| allocator.free(uuid);
    }
};

/// Production wraps Open VSX; tests inject deterministic fixtures. `exact_version`
/// is a requested `@<version>` or null for the latest compatible version.
/// `prefer_prerelease` mirrors `installPreReleaseVersion`.
pub const Gallery = struct {
    context: *anyopaque,
    resolve: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        io: std.Io,
        identifier: []const u8,
        exact_version: ?[]const u8,
        prefer_prerelease: bool,
    ) anyerror!?GalleryPackage,
};

pub const InstallOptions = struct {
    git_args: []const []const u8 = &.{},
    npm_script: ?[]const u8 = null,
    pre_release: bool = false,
    force: bool = false,
};

pub const ExtensionManagementCLI = struct {
    allocator: Allocator,
    io: std.Io,
    location: Location,
    output: Output,
    gallery: ?Gallery = null,

    pub fn init(allocator: Allocator, io: std.Io, location: Location, output: Output, gallery: ?Gallery) ExtensionManagementCLI {
        return .{ .allocator = allocator, .io = io, .location = location, .output = output, .gallery = gallery };
    }

    pub fn listExtensions(self: *ExtensionManagementCLI, show_versions: bool, category: ?[]const u8) !void {
        var inventory = try scanner.scanAllExtensions(self.allocator, self.io, null, self.location.user);
        defer inventory.deinit(self.allocator);

        var filtered: std.ArrayList(*const scanner.ScannedExtension) = .empty;
        defer filtered.deinit(self.allocator);

        if (category) |value| {
            if (value.len > 0) {
                if (!isValidCategory(value)) {
                    self.output.info("Invalid category please enter a valid category. To list valid categories run --category without a category specified");
                    return;
                }
                for (inventory.all) |extension| {
                    if (hasCategory(extension, value)) try filtered.append(self.allocator, extension);
                }
            } else {
                self.output.info("Possible Categories: ");
                for (extensions.EXTENSION_CATEGORIES) |candidate| {
                    const lowered = try std.ascii.allocLowerString(self.allocator, candidate);
                    defer self.allocator.free(lowered);
                    self.output.info(lowered);
                }
                return;
            }
        } else {
            try filtered.appendSlice(self.allocator, inventory.all);
        }

        support_sort.stable(*const scanner.ScannedExtension, filtered.items, {}, lessThanIdentifier);
        var last_id: ?[]const u8 = null;
        for (filtered.items) |extension| {
            if (last_id) |previous| {
                if (std.mem.eql(u8, previous, extension.identifier)) continue;
            }
            last_id = extension.identifier;
            if (show_versions) {
                try self.infoFmt("{s}@{s}", .{ extension.identifier, extension.version });
            } else {
                self.output.info(extension.identifier);
            }
        }
    }

    pub fn installExtensions(
        self: *ExtensionManagementCLI,
        gallery_input: []const []const u8,
        builtin_input: []const []const u8,
        options: InstallOptions,
    ) !void {
        var failed: std.ArrayList([]const u8) = .empty;
        defer failed.deinit(self.allocator);

        if (gallery_input.len > 0) {
            self.output.info("Installing extensions...");
        }

        var package_inputs: std.ArrayList([]const u8) = .empty;
        defer package_inputs.deinit(self.allocator);
        var gallery_installs: std.ArrayList(GalleryInstall) = .empty;
        defer {
            for (gallery_installs.items) |install| install.deinit(self.allocator);
            gallery_installs.deinit(self.allocator);
        }

        for (gallery_input) |input| try self.parseInstall(input, false, options, &package_inputs, &gallery_installs);
        for (builtin_input) |input| try self.parseInstall(input, true, options, &package_inputs, &gallery_installs);

        var inventory = try scanner.scanAllExtensions(self.allocator, self.io, self.location.system, self.location.user);
        defer inventory.deinit(self.allocator);

        self.installBatch(package_inputs.items, gallery_installs.items, inventory.all, options, &failed) catch |err| {
            // Mirrors the outer catch in `installExtensions`: log, then
            // rethrow so the process exits with a failure status.
            try self.errorFmt("Error while installing extensions: {s}", .{@errorName(err)});
            return err;
        };

        if (failed.items.len > 0) {
            const joined = try std.mem.join(self.allocator, ", ", failed.items);
            defer self.allocator.free(joined);
            try self.errorFmt("Failed Installing Extensions: {s}", .{joined});
            return error.InstallFailed;
        }
    }

    pub fn uninstallExtensions(self: *ExtensionManagementCLI, inputs: []const []const u8, force: bool) !void {
        for (inputs) |input| {
            var identity: ?management.VSIXIdentity = null;
            defer if (identity) |value| value.deinit(self.allocator);
            const identifier = if (isVSIXPath(input)) blk: {
                identity = try management.readVSIXIdentity(self.allocator, self.io, input);
                break :blk identity.?.identifier;
            } else input;

            // Upstream reloads the installed list for every operand, so a
            // repeated operand observes the first removal.
            var inventory = try scanner.scanAllExtensions(self.allocator, self.io, self.location.system, self.location.user);
            defer inventory.deinit(self.allocator);

            var matches: std.ArrayList(*const scanner.ScannedExtension) = .empty;
            defer matches.deinit(self.allocator);
            for (inventory.all) |extension| {
                if (util.areSameExtensions(extension.identifier, identifier)) try matches.append(self.allocator, extension);
            }

            if (matches.items.len == 0) {
                const message = try std.fmt.allocPrint(self.allocator, "Extension '{s}' is not installed.\n{s}", .{ identifier, use_id });
                defer self.allocator.free(message);
                self.output.err(message);
                return error.ExtensionNotInstalled;
            }
            if (hasSystem(matches.items)) {
                try self.infoFmt("Extension '{s}' is a Built-in extension and cannot be uninstalled", .{identifier});
                return;
            }
            if (!force and hasMarkedBuiltin(matches.items)) {
                try self.infoFmt("Extension '{s}' is marked as a Built-in extension by user. Please use '--force' option to uninstall it.", .{identifier});
                return;
            }

            try self.infoFmt("Uninstalling {s}...", .{identifier});
            for (matches.items) |extension| {
                try management.uninstall(self.allocator, self.io, self.location.user, extension.identifier);
            }
            try self.infoFmt("Extension '{s}' was successfully uninstalled!", .{identifier});
        }
    }

    pub fn updateExtensions(self: *ExtensionManagementCLI) !void {
        var inventory = try scanner.scanAllExtensions(self.allocator, self.io, null, self.location.user);
        defer inventory.deinit(self.allocator);

        try self.traceFmt("Fetching latest versions for {d} extensions", .{inventory.all.len});
        const gallery = self.gallery orelse {
            self.output.info("No extension to update");
            return;
        };

        const Update = struct {
            extension: *const scanner.ScannedExtension,
            package: GalleryPackage,
        };
        var updates: std.ArrayList(Update) = .empty;
        defer {
            for (updates.items) |update| update.package.deinit(self.allocator);
            updates.deinit(self.allocator);
        }

        for (inventory.all) |extension| {
            // Upstream skips unpublished extensions (no identifier uuid). The
            // scanner has no uuid unless the profile selected one; the
            // Minecode plan queries every installed user extension instead.
            const package = gallery.resolve(gallery.context, self.allocator, self.io, extension.identifier, null, isPreRelease(extension)) catch |err| {
                try self.errorFmt("Error while updating extension {s}: {s}", .{ extension.identifier, @errorName(err) });
                return error.UpdateFailed;
            } orelse continue;
            if (util.compareExtensionVersions(package.version, extension.version) == .gt) {
                errdefer package.deinit(self.allocator);
                try updates.append(self.allocator, .{ .extension = extension, .package = package });
            } else {
                package.deinit(self.allocator);
            }
        }

        if (updates.items.len == 0) {
            self.output.info("No extension to update");
            return;
        }

        var identifiers: std.ArrayList([]const u8) = .empty;
        defer identifiers.deinit(self.allocator);
        for (updates.items) |update| try identifiers.append(self.allocator, update.extension.identifier);
        const joined = try std.mem.join(self.allocator, ", ", identifiers.items);
        defer self.allocator.free(joined);
        try self.infoFmt("Updating extensions: {s}", .{joined});

        var failed = false;
        for (updates.items) |update| {
            var source: GallerySource = .{ .gallery = gallery };
            management.installGalleryPackageWithSource(
                self.allocator,
                self.io,
                self.location.user,
                self.location.system,
                update.package.bytes,
                update.extension.identifier,
                update.package.version,
                .{ .context = &source, .resolve = GallerySource.resolve, .verify = noopVerify },
                isPreRelease(update.extension),
                false,
                update.package.target_platform,
                update.package.uuid,
                false,
            ) catch |err| {
                try self.errorFmt("Error while updating extension {s}: {s}", .{ update.extension.identifier, @errorName(err) });
                failed = true;
                continue;
            };
            try self.infoFmt("Extension '{s}' v{s} was successfully updated.", .{ update.extension.identifier, update.package.version });
        }
        if (failed) return error.UpdateFailed;
    }

    const GalleryInstall = struct {
        id: []u8,
        version: ?[]u8,
        prerelease: bool,
        is_builtin: bool,
        prefer_prerelease: bool,

        fn deinit(self: GalleryInstall, allocator: Allocator) void {
            allocator.free(self.id);
            if (self.version) |version| allocator.free(version);
        }
    };

    fn parseInstall(
        self: *ExtensionManagementCLI,
        input: []const u8,
        is_builtin: bool,
        options: InstallOptions,
        package_inputs: *std.ArrayList([]const u8),
        gallery_installs: *std.ArrayList(GalleryInstall),
    ) !void {
        if (isVSIXPath(input) or (!is_builtin and git_package.isRepository(input))) {
            try package_inputs.append(self.allocator, input);
            return;
        }
        var parsed = try util.getIdAndVersion(self.allocator, input);
        errdefer parsed.deinit(self.allocator);
        var version = parsed.version;
        const prerelease = if (version) |value| std.mem.eql(u8, value, "prerelease") else false;
        if (prerelease) {
            // `@prerelease` is a release channel, not an exact version.
            self.allocator.free(version.?);
            version = null;
            parsed.version = null;
        }
        try gallery_installs.append(self.allocator, .{
            .id = parsed.id,
            .version = version,
            .prerelease = prerelease,
            .is_builtin = is_builtin,
            .prefer_prerelease = prerelease or options.pre_release,
        });
    }

    fn installBatch(
        self: *ExtensionManagementCLI,
        package_inputs: []const []const u8,
        installs: []const GalleryInstall,
        installed: []const *const scanner.ScannedExtension,
        options: InstallOptions,
        failed: *std.ArrayList([]const u8),
    ) !void {
        for (package_inputs) |input| {
            const package = if (git_package.isRepository(input))
                git_package.prepare(self.allocator, self.io, self.location.user, input, options.git_args, options.npm_script) catch |err| {
                    try self.errorFmt("Error preparing extension {s}: {s}", .{ input, @errorName(err) });
                    try failed.append(self.allocator, input);
                    continue;
                }
            else
                null;
            defer if (package) |p| p.deinit(self.allocator, self.io);
            try self.installVSIX(input, package, options.force, installed, failed);
        }
        try self.installGallery(installs, installed, options.force, failed);
    }

    fn installVSIX(
        self: *ExtensionManagementCLI,
        input: []const u8,
        package: ?git_package.Package,
        force: bool,
        installed: []const *const scanner.ScannedExtension,
        failed: *std.ArrayList([]const u8),
    ) !void {
        const path = if (package) |p| p.path else input;
        const identity = management.readVSIXIdentity(self.allocator, self.io, path) catch |err| {
            // Upstream `getManifest` failure is logged and the path is
            // collected; the identifier is not known at this point.
            try self.errorFmt("Error while installing extension {s}: {s}", .{ input, @errorName(err) });
            try failed.append(self.allocator, input);
            return;
        };
        defer identity.deinit(self.allocator);

        if (findInstalled(installed, identity.identifier)) |existing| {
            if (!force and util.compareExtensionVersions(existing.version, identity.version) == .gt) {
                try self.infoFmt("A newer version of extension '{s}' v{s} is already installed. Use '--force' option to downgrade to older version.", .{ existing.identifier, existing.version });
                return;
            }
        }

        management.installVSIXFileWithRevision(self.allocator, self.io, self.location.user, self.location.system, "", path, if (package) |p| p.revision else null) catch |err| {
            try self.errorFmt("Error while installing extension {s}: {s}", .{ identity.identifier, @errorName(err) });
            try failed.append(self.allocator, input);
            return;
        };
        try self.infoFmt("Extension '{s}' was successfully installed.", .{if (package != null) identity.identifier else std.fs.path.basename(path)});
    }

    const PendingInstall = struct {
        id: []const u8,
        prefer_prerelease: bool,
        package: GalleryPackage,
    };

    fn installGallery(
        self: *ExtensionManagementCLI,
        installs: []const GalleryInstall,
        installed: []const *const scanner.ScannedExtension,
        force: bool,
        failed: *std.ArrayList([]const u8),
    ) !void {
        var pending: std.ArrayList(PendingInstall) = .empty;
        defer {
            for (pending.items) |install| install.package.deinit(self.allocator);
            pending.deinit(self.allocator);
        }

        // Upstream filters the whole batch (printing already-installed and
        // installing messages) before installing any package.
        for (installs) |install| {
            const installed_extension = findInstalled(installed, install.id);
            if (installed_extension) |existing| {
                // Upstream's vestigial `installOptions.preRelease = false`
                // assignment is not read by the gallery query.
                if (!force and (install.version == null or (install.prerelease and isPreRelease(existing)))) {
                    try self.infoFmt("Extension '{s}' v{s} is already installed. Use '--force' option to update to latest version or provide '@<version>' to install a specific version, for example: '{s}@1.2.3'.", .{ install.id, existing.version, install.id });
                    continue;
                }
                if (install.version) |version| {
                    if (std.mem.eql(u8, version, existing.version)) {
                        try self.infoFmt("Extension '{s}@{s}' is already installed.", .{ install.id, version });
                        continue;
                    }
                }
            }

            // Without a resolver gallery ids cannot be found; the headless
            // entry always supplies one for install/update commands.
            const gallery = self.gallery orelse null;
            const package: ?GalleryPackage = if (gallery) |service| blk: {
                // `getGalleryExtensions` does not query identifiers that do
                // not match EXTENSION_IDENTIFIER_REGEX.
                if (!util.isValidExtensionIdentifier(install.id)) break :blk null;
                break :blk try service.resolve(service.context, self.allocator, self.io, install.id, install.version, install.prefer_prerelease);
            } else null;
            if (package == null) {
                const display = if (install.version) |version|
                    try std.fmt.allocPrint(self.allocator, "{s}@{s}", .{ install.id, version })
                else
                    install.id;
                defer if (install.version != null) self.allocator.free(display);
                const message = try std.fmt.allocPrint(self.allocator, "Extension '{s}' not found.\n{s}", .{ display, use_id });
                defer self.allocator.free(message);
                self.output.err(message);
                try failed.append(self.allocator, install.id);
                continue;
            }
            const selected = package.?;
            errdefer selected.deinit(self.allocator);

            if (installed_extension) |existing| {
                if (std.mem.eql(u8, selected.version, existing.version)) {
                    if (install.version) |version| {
                        try self.infoFmt("Extension '{s}@{s}' is already installed.", .{ install.id, version });
                    } else {
                        try self.infoFmt("Extension '{s}' is already installed.", .{install.id});
                    }
                    selected.deinit(self.allocator);
                    continue;
                }
                try self.infoFmt("Updating the extension '{s}' to the version {s}", .{ install.id, selected.version });
            }

            if (install.is_builtin) {
                if (install.version) |version| {
                    try self.infoFmt("Installing builtin extension '{s}' v{s}...", .{ install.id, version });
                } else {
                    try self.infoFmt("Installing builtin extension '{s}'...", .{install.id});
                }
            } else if (install.version) |version| {
                try self.infoFmt("Installing extension '{s}' v{s}...", .{ install.id, version });
            } else {
                try self.infoFmt("Installing extension '{s}'...", .{install.id});
            }

            try pending.append(self.allocator, .{ .id = install.id, .prefer_prerelease = install.prefer_prerelease, .package = selected });
        }

        for (pending.items) |install| {
            var source: GallerySource = .{ .gallery = self.gallery.? };
            management.installGalleryPackageWithSource(
                self.allocator,
                self.io,
                self.location.user,
                self.location.system,
                install.package.bytes,
                install.id,
                install.package.version,
                .{ .context = &source, .resolve = GallerySource.resolve, .verify = noopVerify },
                install.prefer_prerelease,
                false,
                install.package.target_platform,
                install.package.uuid,
                false,
            ) catch |err| {
                try self.errorFmt("Error while installing extension {s}: {s}", .{ install.id, @errorName(err) });
                try failed.append(self.allocator, install.id);
                continue;
            };
            try self.infoFmt("Extension '{s}' v{s} was successfully installed.", .{ install.id, install.package.version });
        }
    }

    fn infoFmt(self: *ExtensionManagementCLI, comptime format: []const u8, args: anytype) !void {
        const message = try std.fmt.allocPrint(self.allocator, format, args);
        defer self.allocator.free(message);
        self.output.info(message);
    }

    fn errorFmt(self: *ExtensionManagementCLI, comptime format: []const u8, args: anytype) !void {
        const message = try std.fmt.allocPrint(self.allocator, format, args);
        defer self.allocator.free(message);
        self.output.err(message);
    }

    fn traceFmt(self: *ExtensionManagementCLI, comptime format: []const u8, args: anytype) !void {
        if (self.output.trace_fn == null) return;
        const message = try std.fmt.allocPrint(self.allocator, format, args);
        defer self.allocator.free(message);
        self.output.trace(message);
    }
};

/// Dependency/pack resolver for the install transaction. It delegates to the
/// injected gallery and transfers package ownership to the transaction.
const GallerySource = struct {
    gallery: Gallery,

    fn resolve(context: *anyopaque, allocator: Allocator, io: std.Io, identifier: []const u8, prerelease: bool) anyerror!?management.Package {
        const self: *GallerySource = @ptrCast(@alignCast(context));
        const package = (try self.gallery.resolve(self.gallery.context, allocator, io, identifier, null, prerelease)) orelse return null;
        return .{
            .bytes = package.bytes,
            .version = package.version,
            .target_platform = package.target_platform,
            .uuid = package.uuid,
        };
    }
};

/// The headless CLI layer does not verify signatures; the gallery resolver and
/// the platform wiring own that concern.
fn noopVerify(_: *anyopaque, _: Allocator, _: std.Io, _: std.Io.Dir, _: []const u8, _: []const u8, _: ?[]const u8, _: []const u8) anyerror!void {}

fn isVSIXPath(value: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(value, ".vsix");
}

fn isValidCategory(category: []const u8) bool {
    for (extensions.EXTENSION_CATEGORIES) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate, category)) return true;
    }
    return false;
}

fn hasCategory(extension: *const scanner.ScannedExtension, category: []const u8) bool {
    for (extension.categories) |candidate| {
        if (std.ascii.eqlIgnoreCase(candidate, category)) return true;
    }
    return false;
}

fn findInstalled(installed: []const *const scanner.ScannedExtension, identifier: []const u8) ?*const scanner.ScannedExtension {
    for (installed) |extension| {
        if (util.areSameExtensions(extension.identifier, identifier)) return extension;
    }
    return null;
}

fn hasSystem(matches: []const *const scanner.ScannedExtension) bool {
    for (matches) |extension| {
        if (extension.isBuiltin()) return true;
    }
    return false;
}

fn hasMarkedBuiltin(matches: []const *const scanner.ScannedExtension) bool {
    for (matches) |extension| {
        if (isMarkedBuiltin(extension)) return true;
    }
    return false;
}

fn isMarkedBuiltin(extension: *const scanner.ScannedExtension) bool {
    return metadataBool(extension, "isBuiltin");
}

/// Release channel recorded by the profile metadata (`__metadata.preRelease`).
fn isPreRelease(extension: *const scanner.ScannedExtension) bool {
    return metadataBool(extension, "preRelease");
}

fn metadataBool(extension: *const scanner.ScannedExtension, key: []const u8) bool {
    if (extension.manifest.value != .object) return false;
    const metadata = extension.manifest.value.object.get("__metadata") orelse return false;
    if (metadata != .object) return false;
    const value = metadata.object.get(key) orelse return false;
    return value == .bool and value.bool;
}

fn lessThanIdentifier(_: void, a: *const scanner.ScannedExtension, b: *const scanner.ScannedExtension) bool {
    return std.mem.order(u8, a.identifier, b.identifier) == .lt;
}
