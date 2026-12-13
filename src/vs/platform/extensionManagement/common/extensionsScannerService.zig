// Port of the extension location scan from
// `src/vs/platform/extensionManagement/common/extensionsScannerService.ts`
// (`ExtensionsScanner.scanExtensionsFromLocation`, `scanExtension`,
// `scanExtensionManifest`, `scanAllExtensions`, `dedupExtensions` and the
// NLS subset of `extensionNls.ts`).
//
// The scanner reads package manifests and uses the default profile
// (`extensions.json`) to choose active user versions when present. It owns the manifest metadata the
// Extensions view and the declarative registry consume: NLS-resolved
// displayName/description, the gallery identifier, the contributed categories
// and the parsed manifest.
//
// Terminal adaptations:
// - The manifest JSON is parsed after `stripJsonc`, matching the JSONC
//   tolerance of upstream's manifest parser.
// - Only the default `package.nls.json` is loaded; localized
//   `package.nls.<locale>.json` files and contribution-point localization are
//   not ported.
// - `engines.vscode` compatibility is checked for presence only (the semver
//   range check needs the product version and is not ported).
// - `ScanResult` keeps the raw system/user scans for inventory reporting and
//   the merged effective descriptions for contributions and host startup.
const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const util = @import("extensionManagementUtil.zig");
const profiles = @import("extensionsProfileScannerService.zig");
const configuration_models = @import("../../configuration/common/configurationModels.zig");

pub const ExtensionType = enum { system, user };

pub const ScannedExtension = struct {
    location: []u8,
    /// `getGalleryExtensionId(publisher, name)`, i.e. the lowercased id.
    identifier: []u8,
    name: []u8,
    publisher: []u8,
    version: []u8,
    /// NLS-resolved manifest `displayName`, else the manifest `name`.
    display_name: []u8,
    /// NLS-resolved manifest `description`, else an empty string.
    description: []u8,
    categories: [][]u8,
    extension_type: ExtensionType,
    manifest: std.json.Parsed(std.json.Value),

    pub fn isBuiltin(self: ScannedExtension) bool {
        return self.extension_type == .system;
    }

    pub fn deinit(self: *ScannedExtension, allocator: Allocator) void {
        allocator.free(self.location);
        allocator.free(self.identifier);
        allocator.free(self.name);
        allocator.free(self.publisher);
        allocator.free(self.version);
        allocator.free(self.display_name);
        allocator.free(self.description);
        for (self.categories) |category| allocator.free(category);
        allocator.free(self.categories);
        self.manifest.deinit();
    }
};

/// Scans the direct child directories of `location` for extension manifests,
/// skipping dot-directories for user extensions. A missing directory scans as
/// empty, matching a fresh VS Code install that has never added an extension.
pub fn scanExtensionsFromLocation(
    allocator: Allocator,
    io: std.Io,
    location: []const u8,
    extension_type: ExtensionType,
) ![]ScannedExtension {
    var dir = std.Io.Dir.cwd().openDir(io, location, .{ .iterate = true }) catch {
        return allocator.alloc(ScannedExtension, 0);
    };
    defer dir.close(io);

    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |path| allocator.free(path);
        candidates.deinit(allocator);
    }

    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        // Do not consider user extension folders starting with `.`.
        if (extension_type == .user and entry.name.len > 0 and entry.name[0] == '.') continue;
        // Follow symlinks like `IFileService.resolve` does: linked extension
        // folders are supported by VS Code's scanner. Avoid an extra stat
        // syscall when the directory iterator already reports a directory or
        // regular file.
        switch (entry.kind) {
            .directory => {},
            .sym_link, .unknown => {
                const stat = dir.statFile(io, entry.name, .{}) catch continue;
                if (stat.kind != .directory) continue;
            },
            else => continue,
        }
        const child = try std.fs.path.join(allocator, &.{ location, entry.name });
        errdefer allocator.free(child);
        try candidates.append(allocator, child);
    }

    var extensions: std.ArrayList(ScannedExtension) = .empty;
    errdefer {
        for (extensions.items) |*extension| extension.deinit(allocator);
        extensions.deinit(allocator);
    }
    try extensions.ensureTotalCapacity(allocator, candidates.items.len);

    if (candidates.items.len >= 4) {
        const Slot = struct {
            path: []const u8,
            result: ?ScannedExtension = null,
            err: ?anyerror = null,
        };
        const Worker = struct {
            fn run(alloc: Allocator, worker_io: std.Io, ext_type: ExtensionType, slot: *Slot) void {
                slot.result = scanExtension(alloc, worker_io, slot.path, ext_type) catch |err| {
                    slot.err = err;
                    return;
                };
            }
        };
        const slots = try allocator.alloc(Slot, candidates.items.len);
        defer {
            for (slots) |*slot| {
                if (slot.result) |*ext| ext.deinit(allocator);
            }
            allocator.free(slots);
        }
        for (candidates.items, slots) |path, *slot| {
            slot.* = .{ .path = path };
        }
        var group: std.Io.Group = .init;
        for (slots) |*slot| {
            group.async(io, Worker.run, .{ allocator, io, extension_type, slot });
        }
        group.await(io) catch {};
        for (slots) |*slot| {
            if (slot.err) |err| return err;
            if (slot.result) |extension| {
                slot.result = null;
                extensions.appendAssumeCapacity(extension);
            }
        }
    } else {
        for (candidates.items) |child| {
            const extension = (try scanExtension(allocator, io, child, extension_type)) orelse continue;
            extensions.appendAssumeCapacity(extension);
        }
    }

    // Make sure extensions are in the same order always, like upstream.
    support_sort.unstable(ScannedExtension, extensions.items, {}, lessThanLocation);
    return extensions.toOwnedSlice(allocator);
}

/// Scans roots that are either one extension or a collection of extensions,
/// like the declarative registry's existing root handling. A root whose
/// `package.json` is not a valid extension manifest is treated as a directory
/// of extensions (`vscode/extensions/package.json` is such a collection
/// manifest). Missing roots are skipped.
pub fn scanExtensionsFromRoots(
    allocator: Allocator,
    io: std.Io,
    roots: []const []const u8,
    extension_type: ExtensionType,
) ![]ScannedExtension {
    var extensions: std.ArrayList(ScannedExtension) = .empty;
    errdefer {
        for (extensions.items) |*extension| extension.deinit(allocator);
        extensions.deinit(allocator);
    }

    for (roots) |root| {
        const absolute = std.Io.Dir.cwd().realPathFileAlloc(io, root, allocator) catch continue;
        defer allocator.free(absolute);
        if (try scanExtension(allocator, io, absolute, extension_type)) |extension| {
            extensions.append(allocator, extension) catch |err| {
                var owned = extension;
                owned.deinit(allocator);
                return err;
            };
            continue;
        }
        const children = try scanExtensionsFromLocation(allocator, io, absolute, extension_type);
        // Ownership of each scanned extension transfers to `extensions`; only
        // the slice that holds them is temporary.
        defer allocator.free(children);
        for (children, 0..) |extension, index| {
            extensions.append(allocator, extension) catch |err| {
                for (children[index..]) |*remaining| remaining.deinit(allocator);
                return err;
            };
        }
    }

    support_sort.stable(ScannedExtension, extensions.items, {}, lessThanLocation);
    return extensions.toOwnedSlice(allocator);
}

/// Port of `AbstractExtensionsScannerService.scanAllExtensions`: scans the
/// system (installed) and user locations and merges them by identifier.
/// `all` points into `system`/`user`; a user extension replaces the system
/// entry only when its version is strictly newer, matching upstream
/// `dedupExtensions` for the valid-manifest case.
pub const ScanResult = struct {
    system: []ScannedExtension,
    user: []ScannedExtension,
    all: []const *const ScannedExtension,

    pub fn deinit(self: *ScanResult, allocator: Allocator) void {
        for (self.system) |*extension| extension.deinit(allocator);
        allocator.free(self.system);
        for (self.user) |*extension| extension.deinit(allocator);
        allocator.free(self.user);
        allocator.free(self.all);
        self.* = undefined;
    }

    pub fn find(self: ScanResult, identifier: []const u8) ?*const ScannedExtension {
        for (self.all) |extension| {
            if (util.areSameExtensions(extension.identifier, identifier)) return extension;
        }
        return null;
    }
};

pub fn scanAllExtensions(
    allocator: Allocator,
    io: std.Io,
    system_location: ?[]const u8,
    user_location: ?[]const u8,
) !ScanResult {
    var system: []ScannedExtension = &.{};
    var system_owned = false;
    errdefer if (system_owned) {
        for (system) |*extension| extension.deinit(allocator);
        allocator.free(system);
    };
    var user: []ScannedExtension = &.{};
    var user_owned = false;
    errdefer if (user_owned) {
        for (user) |*extension| extension.deinit(allocator);
        allocator.free(user);
    };
    var profile: ?profiles.Profile = null;
    defer if (profile) |*value| value.deinit();

    if (system_location != null and user_location != null) {
        const ScanJob = struct {
            result: []ScannedExtension = &.{},
            owned: bool = false,
            err: ?anyerror = null,
            fn run(alloc: Allocator, worker_io: std.Io, location: []const u8, ext_type: ExtensionType, job: *@This()) void {
                job.result = scanExtensionsFromLocation(alloc, worker_io, location, ext_type) catch |err| {
                    job.err = err;
                    return;
                };
                job.owned = true;
            }
        };
        const ProfileJob = struct {
            result: ?profiles.Profile = null,
            err: ?anyerror = null,
            fn run(alloc: Allocator, worker_io: std.Io, location: []const u8, job: *@This()) void {
                job.result = profiles.Profile.load(alloc, worker_io, location) catch |err| {
                    job.err = err;
                    return;
                };
            }
        };
        var system_job: ScanJob = .{};
        var user_job: ScanJob = .{};
        var profile_job: ProfileJob = .{};
        errdefer {
            if (system_job.owned) {
                for (system_job.result) |*extension| extension.deinit(allocator);
                allocator.free(system_job.result);
            }
            if (user_job.owned) {
                for (user_job.result) |*extension| extension.deinit(allocator);
                allocator.free(user_job.result);
            }
            if (profile_job.result) |*value| value.deinit();
        }
        var group: std.Io.Group = .init;
        group.async(io, ScanJob.run, .{ allocator, io, system_location.?, .system, &system_job });
        group.async(io, ScanJob.run, .{ allocator, io, user_location.?, .user, &user_job });
        group.async(io, ProfileJob.run, .{ allocator, io, user_location.?, &profile_job });
        group.await(io) catch {};
        if (system_job.err) |err| return err;
        if (user_job.err) |err| return err;
        if (profile_job.err) |err| return err;
        system = system_job.result;
        system_owned = system_job.owned;
        system_job.owned = false;
        user = user_job.result;
        user_owned = user_job.owned;
        user_job.owned = false;
        profile = profile_job.result;
        profile_job.result = null;
    } else {
        system = if (system_location) |location|
            try scanExtensionsFromLocation(allocator, io, location, .system)
        else
            try allocator.alloc(ScannedExtension, 0);
        system_owned = true;
        user = if (user_location) |location|
            try scanExtensionsFromLocation(allocator, io, location, .user)
        else
            try allocator.alloc(ScannedExtension, 0);
        user_owned = true;
        profile = if (user_location) |location| try profiles.Profile.load(allocator, io, location) else null;
    }
    var merged: std.ArrayList(*const ScannedExtension) = .empty;
    errdefer merged.deinit(allocator);
    try merged.ensureTotalCapacity(allocator, system.len + user.len);
    for (system) |*extension| merged.appendAssumeCapacity(extension);
    for (user) |*extension| {
        if (profile) |*selection| {
            if (!selection.selected(extension.identifier, extension.version, std.fs.path.basename(extension.location))) continue;
            if (selection.metadata(extension.identifier, extension.version)) |metadata| {
                if (metadata == .object and extension.manifest.value == .object) {
                    const scratch = extension.manifest.arena.allocator();
                    const raw = try std.json.Stringify.valueAlloc(scratch, metadata, .{});
                    try extension.manifest.value.object.put(scratch, "__metadata", try std.json.parseFromSliceLeaky(std.json.Value, scratch, raw, .{}));
                }
            }
            if (selection.uuid(extension.identifier, extension.version)) |uuid| {
                if (extension.manifest.value == .object) {
                    const scratch = extension.manifest.arena.allocator();
                    var metadata = extension.manifest.value.object.get("__metadata") orelse std.json.Value{ .object = .empty };
                    if (metadata != .object) metadata = .{ .object = .empty };
                    try metadata.object.put(scratch, "id", .{ .string = try scratch.dupe(u8, uuid) });
                    try extension.manifest.value.object.put(scratch, "__metadata", metadata);
                }
            }
        }
        var existing_index: ?usize = null;
        for (merged.items, 0..) |existing, index| {
            if (!util.areSameExtensions(existing.identifier, extension.identifier)) continue;
            existing_index = index;
            break;
        }
        if (existing_index) |index| {
            // A user extension replaces the system entry only when it is a
            // newer version; equal versions keep the system entry.
            if (util.compareExtensionVersions(extension.version, merged.items[index].version) == .gt) {
                merged.items[index] = extension;
            }
        } else {
            merged.append(allocator, extension) catch |err| return err;
        }
    }

    return .{
        .system = system,
        .user = user,
        .all = try merged.toOwnedSlice(allocator),
    };
}

pub fn findExtension(extensions: []const ScannedExtension, identifier: []const u8) ?*const ScannedExtension {
    for (extensions) |*extension| {
        if (util.areSameExtensions(extension.identifier, identifier)) return extension;
    }
    return null;
}

fn scanExtension(
    allocator: Allocator,
    io: std.Io,
    location: []const u8,
    extension_type: ExtensionType,
) !?ScannedExtension {
    const manifest_path = try std.fs.path.join(allocator, &.{ location, "package.json" });
    defer allocator.free(manifest_path);

    const content = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .unlimited) catch return null;
    defer allocator.free(content);

    const sanitized = configuration_models.stripJsoncCow(allocator, content) catch return null;
    defer sanitized.deinit(allocator);
    var manifest = std.json.parseFromSlice(std.json.Value, allocator, sanitized.slice, .{}) catch return null;
    var keep_manifest = false;
    defer if (!keep_manifest) manifest.deinit();

    const object = switch (manifest.value) {
        .object => |object| object,
        else => return null,
    };
    const name = stringField(object, "name") orelse return null;
    if (name.len == 0) return null;
    const version = stringField(object, "version") orelse return null;
    if (version.len == 0) return null;
    // Upstream's extension validator rejects a manifest without an engine
    // declaration. The range is not checked; see the file header.
    const engines = object.get("engines") orelse return null;
    if (engines != .object) return null;
    if (stringField(engines.object, "vscode") == null) return null;

    // Allow a missing publisher so the authoring experience stays smooth.
    const publisher = if (stringField(object, "publisher")) |publisher|
        if (publisher.len > 0) publisher else util.undefined_publisher
    else
        util.undefined_publisher;

    const identifier = try util.getGalleryExtensionId(allocator, publisher, name);
    errdefer allocator.free(identifier);
    const owned_location = try allocator.dupe(u8, location);
    errdefer allocator.free(owned_location);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_publisher = try allocator.dupe(u8, publisher);
    errdefer allocator.free(owned_publisher);
    const owned_version = try allocator.dupe(u8, version);
    errdefer allocator.free(owned_version);

    // Read the default NLS file only when a display string uses a key.
    var nls: ?std.json.Parsed(std.json.Value) = null;
    defer if (nls) |*parsed| parsed.deinit();
    const raw_display_name = stringField(object, "displayName");
    const raw_description = stringField(object, "description");
    if (usesNlsKey(raw_display_name) or usesNlsKey(raw_description)) {
        const nls_path = try std.fs.path.join(allocator, &.{ location, "package.nls.json" });
        defer allocator.free(nls_path);
        if (std.Io.Dir.cwd().readFileAlloc(io, nls_path, allocator, .unlimited)) |nls_text| {
            defer allocator.free(nls_text);
            nls = std.json.parseFromSlice(std.json.Value, allocator, nls_text, .{}) catch null;
        } else |_| {}
    }
    const nls_object = if (nls) |parsed| switch (parsed.value) {
        .object => |nls_values| nls_values,
        else => null,
    } else null;

    const display_name = try allocator.dupe(u8, resolveNls(nls_object, raw_display_name orelse name));
    errdefer allocator.free(display_name);
    const description = try allocator.dupe(u8, resolveNls(nls_object, raw_description orelse ""));
    errdefer allocator.free(description);

    var categories: std.ArrayList([]u8) = .empty;
    errdefer {
        for (categories.items) |category| allocator.free(category);
        categories.deinit(allocator);
    }
    if (object.get("categories")) |items| {
        if (items == .array) for (items.array.items) |item| {
            if (item != .string) continue;
            const category = try allocator.dupe(u8, item.string);
            categories.append(allocator, category) catch |err| {
                allocator.free(category);
                return err;
            };
        };
    }

    keep_manifest = true;
    return .{
        .location = owned_location,
        .identifier = identifier,
        .name = owned_name,
        .publisher = owned_publisher,
        .version = owned_version,
        .display_name = display_name,
        .description = description,
        .categories = try categories.toOwnedSlice(allocator),
        .extension_type = extension_type,
        .manifest = manifest,
    };
}

fn usesNlsKey(value: ?[]const u8) bool {
    const text = value orelse return false;
    return text.len > 2 and text[0] == '%' and text[text.len - 1] == '%';
}

fn resolveNls(nls: ?std.json.ObjectMap, raw: []const u8) []const u8 {
    if (!usesNlsKey(raw)) return raw;
    const map = nls orelse return raw;
    const key = raw[1 .. raw.len - 1];
    const value = map.get(key) orelse return raw;
    return switch (value) {
        .string => |text| text,
        else => raw,
    };
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn lessThanLocation(_: void, a: ScannedExtension, b: ScannedExtension) bool {
    return std.mem.order(u8, a.location, b.location) == .lt;
}
