// Port of `vscode-markdown-languageservice/src/config.ts`.
//
// The extension maps user settings into this configuration. Defaults match
// the pinned language-server defaults; path exclusions are evaluated by the
// workspace adapter with the repository's shared glob matcher.
//
// Native adaptation: upstream media preview types live in `util/media.ts` and
// use a fixed extension map. The native configuration exposes that list as
// `imageFileExtensions` so path-completion documentation and the preview can
// share one owner.

const std = @import("std");
const uri_mod = @import("util/uri.zig");
const URI = uri_mod.URI;

pub const PreferredMdPathExtensionStyle = enum {
    auto,
    include_extension,
    remove_extension,
};

pub const LsConfiguration = struct {
    /// File extensions considered Markdown, without a leading dot. The first
    /// entry is the default extension used when appending one.
    markdown_file_extensions: []const []const u8 = &.{"md"},
    /// Extensions of files commonly linked to from Markdown.
    known_linked_to_file_extensions: []const []const u8 = &.{
        "jpg", "jpeg", "png", "gif", "webp", "bmp", "tiff",
    },
    /// Image extensions with a preview representation. Upstream keeps this
    /// list in `util/media.ts`.
    image_file_extensions: []const []const u8 = &.{
        "bmp", "gif", "jpg", "jpeg", "png", "svg", "webp", "ico", "tiff", "tif",
    },
    /// Path globs excluded from cross-file operations.
    exclude_paths: []const []const u8 = &.{
        "**/.*", "**/node_modules/**",
    },
    preferred_md_path_extension_style: PreferredMdPathExtensionStyle = .auto,
};

pub const default_markdown_file_extension = "md";

pub const default_config: LsConfiguration = .{};

pub fn markdownFileExtensions(config: *const LsConfiguration) []const []const u8 {
    return if (config.markdown_file_extensions.len > 0) config.markdown_file_extensions else &.{default_markdown_file_extension};
}

pub fn imageFileExtensions(config: *const LsConfiguration) []const []const u8 {
    return config.image_file_extensions;
}

pub fn looksLikeMarkdownExtension(config: *const LsConfiguration, extension: []const u8) bool {
    var raw = extension;
    if (raw.len > 0 and raw[0] == '.') raw = raw[1..];
    for (markdownFileExtensions(config)) |known| {
        if (std.ascii.eqlIgnoreCase(raw, known)) return true;
    }
    return false;
}

pub fn knownLinkedToExtension(config: *const LsConfiguration, extension: []const u8) bool {
    var raw = extension;
    if (raw.len > 0 and raw[0] == '.') raw = raw[1..];
    for (config.known_linked_to_file_extensions) |known| {
        if (std.ascii.eqlIgnoreCase(raw, known)) return true;
    }
    return false;
}

pub fn isImageFileExtension(config: *const LsConfiguration, extension: []const u8) bool {
    var raw = extension;
    if (raw.len > 0 and raw[0] == '.') raw = raw[1..];
    for (imageFileExtensions(config)) |known| {
        if (std.ascii.eqlIgnoreCase(raw, known)) return true;
    }
    return false;
}

/// Upstream `isExcludedPath`: a path is excluded when any configured glob
/// matches it. The repository's shared matcher replaces picomatch; the
/// expression is compiled per evaluation because this helper has no arena in
/// its upstream signature.
pub fn isExcludedPath(config: *const LsConfiguration, uri: URI) bool {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    return isExcludedPathIn(arena_state.allocator(), config, uri);
}

/// Allocation-controlled `isExcludedPath` used inside a completion request.
pub fn isExcludedPathIn(arena: std.mem.Allocator, config: *const LsConfiguration, uri: URI) bool {
    if (config.exclude_paths.len == 0) return false;
    const glob = @import("../../../../../../../base/common/glob.zig");
    const expression = glob.Expression.init(arena, config.exclude_paths, .{}) catch return false;
    return expression.matches(uri.path);
}

const testing = @import("std").testing;

test "config: extension matching" {
    const config = LsConfiguration{};
    try testing.expect(looksLikeMarkdownExtension(&config, ".MD"));
    try testing.expect(!looksLikeMarkdownExtension(&config, ".txt"));
    try testing.expect(knownLinkedToExtension(&config, "PNG"));
    try testing.expect(isImageFileExtension(&config, "SVG"));
    try testing.expect(!isImageFileExtension(&config, "md"));
}

test "config: isExcludedPath matches upstream exclude globs" {
    const config = LsConfiguration{ .exclude_paths = &.{ "**/sub/**", "**/.*" } };
    try testing.expect(isExcludedPath(&config, .{ .scheme = "file", .path = "/workspace/sub/file.md" }));
    try testing.expect(isExcludedPath(&config, .{ .scheme = "file", .path = "/workspace/sub" }));
    try testing.expect(isExcludedPath(&config, .{ .scheme = "file", .path = "/workspace/.hidden" }));
    try testing.expect(!isExcludedPath(&config, .{ .scheme = "file", .path = "/workspace/a.md" }));
    try testing.expect(!isExcludedPath(&config, .{ .scheme = "file", .path = "/workspace/subway/file.md" }));

    const defaults = LsConfiguration{};
    try testing.expect(isExcludedPath(&defaults, .{ .scheme = "file", .path = "/workspace/node_modules/pkg/readme.md" }));
    try testing.expect(isExcludedPath(&defaults, .{ .scheme = "file", .path = "/workspace/.git" }));
    try testing.expect(!isExcludedPath(&defaults, .{ .scheme = "file", .path = "/workspace/readme.md" }));
}
