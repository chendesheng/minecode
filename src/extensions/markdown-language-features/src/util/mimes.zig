// Port of `extensions/markdown-language-features/src/util/mimes.ts`.

const std = @import("std");

pub const Mime = struct {
    pub const text_uri_list = "text/uri-list";
    pub const text_plain = "text/plain";
};

pub const MediaKind = enum(u8) {
    image = 1,
    video = 2,
    audio = 3,
};

pub fn getMediaKindForMime(mime: []const u8) ?MediaKind {
    const slash = std.mem.indexOfScalar(u8, mime, '/');
    const root = if (slash) |idx| mime[0..idx] else mime;
    if (std.ascii.eqlIgnoreCase(root, "image")) return .image;
    if (std.ascii.eqlIgnoreCase(root, "video")) return .video;
    if (std.ascii.eqlIgnoreCase(root, "audio")) return .audio;
    return null;
}

/// `mediaFileExtensions.get(ext)`.
pub fn mediaKindForExtension(extension: []const u8) ?MediaKind {
    const images = [_][]const u8{
        "avif", "bmp", "gif", "ico", "jpe",  "jpeg", "jpg", "png",
        "psd",  "svg", "tga", "tif", "tiff", "webp",
    };
    const videos = [_][]const u8{ "ogg", "mp4", "mov" };
    const audio = [_][]const u8{ "mp3", "aac", "wav" };
    for (images) |value| if (std.mem.eql(u8, extension, value)) return .image;
    for (videos) |value| if (std.mem.eql(u8, extension, value)) return .video;
    for (audio) |value| if (std.mem.eql(u8, extension, value)) return .audio;
    return null;
}

const testing = std.testing;

test "mimes: media kinds" {
    try testing.expectEqual(@as(?MediaKind, .image), getMediaKindForMime("image/png"));
    try testing.expectEqual(@as(?MediaKind, .video), getMediaKindForMime("video/mp4"));
    try testing.expectEqual(@as(?MediaKind, .audio), getMediaKindForMime("AUDIO/mpeg"));
    try testing.expectEqual(@as(?MediaKind, null), getMediaKindForMime("text/plain"));
    try testing.expectEqual(@as(?MediaKind, .image), mediaKindForExtension("svg"));
    try testing.expectEqual(@as(?MediaKind, .video), mediaKindForExtension("mov"));
    try testing.expectEqual(@as(?MediaKind, .audio), mediaKindForExtension("wav"));
    try testing.expectEqual(@as(?MediaKind, null), mediaKindForExtension("md"));
}
