// Port of the identifier helpers from
// `src/vs/platform/extensionManagement/common/extensionManagementUtil.ts`.
//
// The TUI has no gallery metadata, so the uuid half of `areSameExtensions` is
// not ported: extension identifiers are the id strings VS Code compares when
// no uuid is present.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// `UNDEFINED_PUBLISHER` from `src/vs/platform/extensions/common/extensions.ts`.
pub const undefined_publisher = "undefined_publisher";

pub fn getExtensionId(allocator: Allocator, publisher: []const u8, name: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ publisher, name });
}

pub fn adoptToGalleryExtensionId(allocator: Allocator, id: []const u8) Allocator.Error![]u8 {
    return std.ascii.allocLowerString(allocator, id);
}

pub fn getGalleryExtensionId(allocator: Allocator, publisher: ?[]const u8, name: []const u8) Allocator.Error![]u8 {
    const raw = try getExtensionId(allocator, publisher orelse undefined_publisher, name);
    defer allocator.free(raw);
    return adoptToGalleryExtensionId(allocator, raw);
}

/// The uuid-less branch of `areSameExtensions`: ids compare case-insensitively.
pub fn areSameExtensions(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Ordering subset of the npm `semver.gt`/`semver.eq` calls the scan merge
/// uses. Build metadata is ignored, numeric release segments compare
/// numerically and a release sorts after its prerelease. Prerelease
/// identifiers compare per semver (numeric before alphanumeric). A full semver
/// parser/range matcher is not ported; extension versions are normally plain
/// `major.minor.patch` strings.
pub fn compareExtensionVersions(a: []const u8, b: []const u8) std.math.Order {
    const left = splitVersion(a);
    const right = splitVersion(b);
    const release_order = compareRelease(left.release, right.release);
    if (release_order != .eq) return release_order;
    return comparePrerelease(left.prerelease, right.prerelease);
}

const VersionParts = struct { release: []const u8, prerelease: ?[]const u8 };

fn splitVersion(version: []const u8) VersionParts {
    const without_build = if (std.mem.indexOfScalar(u8, version, '+')) |index| version[0..index] else version;
    if (std.mem.indexOfScalar(u8, without_build, '-')) |index| {
        return .{ .release = without_build[0..index], .prerelease = without_build[index + 1 ..] };
    }
    return .{ .release = without_build, .prerelease = null };
}

fn compareRelease(a: []const u8, b: []const u8) std.math.Order {
    var left = std.mem.splitScalar(u8, a, '.');
    var right = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const left_part = left.next();
        const right_part = right.next();
        if (left_part == null and right_part == null) return .eq;
        const order = compareNumeric(left_part orelse "0", right_part orelse "0");
        if (order != .eq) return order;
    }
}

fn compareNumeric(a: []const u8, b: []const u8) std.math.Order {
    const left = std.fmt.parseInt(u64, a, 10) catch return std.mem.order(u8, a, b);
    const right = std.fmt.parseInt(u64, b, 10) catch return std.mem.order(u8, a, b);
    return std.math.order(left, right);
}

fn comparePrerelease(a: ?[]const u8, b: ?[]const u8) std.math.Order {
    if (a == null and b == null) return .eq;
    if (a == null) return .gt;
    if (b == null) return .lt;
    var left = std.mem.splitScalar(u8, a.?, '.');
    var right = std.mem.splitScalar(u8, b.?, '.');
    while (true) {
        const left_part = left.next();
        const right_part = right.next();
        if (left_part == null and right_part == null) return .eq;
        if (left_part == null) return .lt;
        if (right_part == null) return .gt;
        const left_numeric = std.fmt.parseInt(u64, left_part.?, 10) catch null;
        const right_numeric = std.fmt.parseInt(u64, right_part.?, 10) catch null;
        const order: std.math.Order = if (left_numeric == null and right_numeric == null)
            std.mem.order(u8, left_part.?, right_part.?)
        else if (left_numeric == null)
            .gt
        else if (right_numeric == null)
            .lt
        else
            std.math.order(left_numeric.?, right_numeric.?);
        if (order != .eq) return order;
    }
}

test "compareExtensionVersions orders release segments and prereleases" {
    try std.testing.expectEqual(std.math.Order.eq, compareExtensionVersions("1.0.0", "1.0.0"));
    try std.testing.expectEqual(std.math.Order.lt, compareExtensionVersions("1.0.0", "1.0.1"));
    try std.testing.expectEqual(std.math.Order.gt, compareExtensionVersions("1.10.0", "1.9.9"));
    try std.testing.expectEqual(std.math.Order.gt, compareExtensionVersions("2.0", "1.9.9"));
    try std.testing.expectEqual(std.math.Order.gt, compareExtensionVersions("1.0.0", "1.0.0-beta"));
    try std.testing.expectEqual(std.math.Order.lt, compareExtensionVersions("1.0.0-alpha", "1.0.0-beta"));
    try std.testing.expectEqual(std.math.Order.lt, compareExtensionVersions("1.0.0-2", "1.0.0-10"));
    try std.testing.expectEqual(std.math.Order.eq, compareExtensionVersions("1.0.0+build", "1.0.0"));
}

test "getGalleryExtensionId lowercases publisher and name" {
    const allocator = std.testing.allocator;
    const id = try getGalleryExtensionId(allocator, "Example", "Extension");
    defer allocator.free(id);
    try std.testing.expectEqualStrings("example.extension", id);
}

test "getGalleryExtensionId defaults a missing publisher" {
    const allocator = std.testing.allocator;
    const id = try getGalleryExtensionId(allocator, null, "vim");
    defer allocator.free(id);
    try std.testing.expectEqualStrings("undefined_publisher.vim", id);
}

test "areSameExtensions ignores id case" {
    try std.testing.expect(areSameExtensions("example.extension", "Example.Extension"));
    try std.testing.expect(!areSameExtensions("example.extension", "example.extension-other"));
}

/// Port of `getIdAndVersion` from `extensionManagementUtil.ts`. A trailing
/// `@prerelease` or `@<semver>` is split off only when the whole input matches
/// upstream's identifier-with-version expression; otherwise the complete input
/// is the (lowercased) identifier.
pub const IdAndVersion = struct {
    id: []u8,
    version: ?[]u8,

    pub fn deinit(self: IdAndVersion, allocator: Allocator) void {
        allocator.free(self.id);
        if (self.version) |version| allocator.free(version);
    }
};

pub fn getIdAndVersion(allocator: Allocator, raw: []const u8) Allocator.Error!IdAndVersion {
    var index = raw.len;
    while (index > 0) : (index -= 1) {
        if (raw[index - 1] != '@') continue;
        const id_part = raw[0 .. index - 1];
        const version_part = raw[index..];
        if (!isIdentifierWithoutVersion(id_part)) continue;
        if (!isVersionSuffix(version_part)) continue;
        const id = try std.ascii.allocLowerString(allocator, id_part);
        errdefer allocator.free(id);
        const version = try allocator.dupe(u8, version_part);
        return .{ .id = id, .version = version };
    }
    return .{ .id = try std.ascii.allocLowerString(allocator, raw), .version = null };
}

fn isIdentifierWithoutVersion(value: []const u8) bool {
    if (std.mem.indexOfScalar(u8, value, '\n') != null) return false;
    const dot = std.mem.indexOfScalar(u8, value, '.') orelse return false;
    return dot > 0 and dot + 1 < value.len;
}

fn isVersionSuffix(value: []const u8) bool {
    if (std.mem.eql(u8, value, "prerelease")) return true;
    const without_prerelease = if (std.mem.indexOfScalar(u8, value, '-')) |dash| value[0..dash] else value;
    var parts = std.mem.splitScalar(u8, without_prerelease, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (part.len == 0) return false;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return false;
    }
    return count == 3;
}

/// Port of `EXTENSION_IDENTIFIER_PATTERN` matching.
pub fn isValidExtensionIdentifier(value: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, value, '.') orelse return false;
    if (dot == 0 or dot + 1 >= value.len) return false;
    if (std.mem.indexOfScalarPos(u8, value, dot + 1, '.') != null) return false;
    return isValidIdentifierSegment(value[0..dot]) and isValidIdentifierSegment(value[dot + 1 ..]);
}

fn isValidIdentifierSegment(segment: []const u8) bool {
    if (segment.len == 0) return false;
    if (!std.ascii.isAlphanumeric(segment[0])) return false;
    for (segment[1..]) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return true;
}

test "extensionManagementUtil: getIdAndVersion follows the upstream regex" {
    const allocator = std.testing.allocator;
    {
        const parsed = try getIdAndVersion(allocator, "MS-Python.Python@1.2.3");
        defer parsed.deinit(allocator);
        try std.testing.expectEqualStrings("ms-python.python", parsed.id);
        try std.testing.expectEqualStrings("1.2.3", parsed.version.?);
    }
    {
        const parsed = try getIdAndVersion(allocator, "pub.ext@prerelease");
        defer parsed.deinit(allocator);
        try std.testing.expectEqualStrings("pub.ext", parsed.id);
        try std.testing.expectEqualStrings("prerelease", parsed.version.?);
    }
    {
        const parsed = try getIdAndVersion(allocator, "pub.ext@1.2");
        defer parsed.deinit(allocator);
        try std.testing.expectEqualStrings("pub.ext@1.2", parsed.id);
        try std.testing.expect(parsed.version == null);
    }
    {
        const parsed = try getIdAndVersion(allocator, "Pub.Ext");
        defer parsed.deinit(allocator);
        try std.testing.expectEqualStrings("pub.ext", parsed.id);
        try std.testing.expect(parsed.version == null);
    }
    {
        const parsed = try getIdAndVersion(allocator, "pub.ext@2.0.0-beta.1");
        defer parsed.deinit(allocator);
        try std.testing.expectEqualStrings("pub.ext", parsed.id);
        try std.testing.expectEqualStrings("2.0.0-beta.1", parsed.version.?);
    }
}

test "extensionManagementUtil: validates extension identifiers" {
    try std.testing.expect(isValidExtensionIdentifier("ms-python.python"));
    try std.testing.expect(isValidExtensionIdentifier("a.b"));
    try std.testing.expect(!isValidExtensionIdentifier("publisher"));
    try std.testing.expect(!isValidExtensionIdentifier(".name"));
    try std.testing.expect(!isValidExtensionIdentifier("pub..name"));
    try std.testing.expect(!isValidExtensionIdentifier("pub.na me"));
    try std.testing.expect(!isValidExtensionIdentifier("-pub.name"));
}
