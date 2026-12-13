// Port of `extensions/markdown-language-features/src/languageFeatures/copyFiles/shared.ts`.
//
// The upstream module builds `vscode.SnippetTextEdit`s, `WorkspaceEdit`s and
// `DocumentDropOrPasteEditKind`s. This port keeps the edit payloads as owned
// data: ranges, snippet strings, counts, labels and kinds. Applying the edits
// or registering paste/drop providers is a host consumer.

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const uri_mod = @import("../../util/uri.zig");
const URI = uri_mod.URI;
const mimes = @import("../../util/mimes.zig");
const MediaKind = mimes.MediaKind;
const document = @import("../../util/document.zig");
const uri_list = @import("../../util/uriList.zig");
const snippets = @import("snippets.zig");
const text_document = @import("../../types/textDocument.zig");
const ITextDocument = text_document.ITextDocument;
const Range = text_document.Range;

/// `vscode.DocumentDropOrPasteEditKind` value for the kinds this extension
/// uses. `contains` mirrors the upstream prefix rule.
pub const EditKind = enum {
    empty,
    text,
    uri,
    base_link,
    link,
    image,
    audio,
    video,

    pub fn value(self: EditKind) []const u8 {
        return switch (self) {
            .empty => "",
            .text => "text",
            .uri => "uri",
            .base_link => "markdown.link",
            .link => "markdown.link.uri",
            .image => "markdown.link.image",
            .audio => "markdown.link.audio",
            .video => "markdown.link.video",
        };
    }

    /// `this.value === other.value || other.value.startsWith(this.value + '.')`.
    pub fn contains(self: EditKind, other: EditKind) bool {
        const mine = self.value();
        const theirs = other.value();
        if (std.mem.eql(u8, mine, theirs)) return true;
        if (mine.len == 0) return theirs.len == 0;
        if (!std.mem.startsWith(u8, theirs, mine)) return false;
        return theirs.len > mine.len and theirs[mine.len] == '.';
    }
};

pub const SnippetString = struct {
    value: []const u8,
};

pub const SnippetTextEdit = struct {
    range: Range,
    snippet: SnippetString,
};

pub const LinkKindHint = union(enum) {
    kind: EditKind,
    media,
};

pub const SnippetUri = struct {
    uri: URI,
    str: ?[]const u8 = null,
    kind: ?MediaKind = null,
};

pub const UriListSnippetOptions = struct {
    placeholder_text: ?[]const u8 = null,
    placeholder_start_index: ?usize = null,
    link_kind_hint: ?LinkKindHint = null,
    separator: ?[]const u8 = null,
    preserve_absolute_uris: bool = false,
    video_snippet: ?[]const u8 = null,
    audio_snippet: ?[]const u8 = null,
    workspace_folders: []const URI = &.{},
};

pub const UriSnippet = struct {
    snippet: SnippetString,
    inserted_link_count: usize,
    inserted_image_count: usize,
    inserted_video_count: usize,
    inserted_audio_count: usize,
};

pub const SnippetCounts = struct {
    inserted_audio_count: usize = 0,
    inserted_video_count: usize = 0,
    inserted_image_count: usize = 0,
    inserted_link_count: usize = 0,
};

pub const SnippetLabelAndKind = struct {
    label: []const u8,
    kind: EditKind,
};

pub fn getSnippetLabelAndKind(counter: SnippetCounts) SnippetLabelAndKind {
    if (counter.inserted_video_count > 0 or counter.inserted_audio_count > 0) {
        if (counter.inserted_link_count > 0) {
            return .{ .label = "Insert Markdown Media and Links", .kind = .base_link };
        }
        if (counter.inserted_image_count > 0) {
            return .{ .label = "Insert Markdown Media and Images", .kind = .base_link };
        }
        if (counter.inserted_audio_count > 0 and counter.inserted_video_count == 0) {
            return .{ .label = "Insert Markdown Audio", .kind = .audio };
        }
        if (counter.inserted_video_count > 0 and counter.inserted_audio_count == 0) {
            return .{ .label = "Insert Markdown Video", .kind = .video };
        }
        return .{ .label = "Insert Markdown Media", .kind = .base_link };
    }
    if (counter.inserted_image_count > 0) {
        if (counter.inserted_link_count > 0) {
            return .{ .label = "Insert Markdown Images and Links", .kind = .base_link };
        }
        return .{
            .label = if (counter.inserted_image_count > 1) "Insert Markdown Images" else "Insert Markdown Image",
            .kind = .image,
        };
    }
    return .{
        .label = if (counter.inserted_link_count > 1) "Insert Markdown Links" else "Insert Markdown Link",
        .kind = .link,
    };
}

pub const UriListEdit = struct {
    arena: std.heap.ArenaAllocator,
    edits: []const SnippetTextEdit,
    label: []const u8,
    kind: EditKind,

    pub fn deinit(self: *UriListEdit) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn createInsertUriListEdit(
    allocator: Allocator,
    doc: *const ITextDocument,
    ranges: []const Range,
    url_list: *const uri_list.UriList,
    options: UriListSnippetOptions,
) !?UriListEdit {
    if (ranges.len == 0 or url_list.entries.len == 0) return null;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const uris = try arena.alloc(SnippetUri, url_list.entries.len);
    for (url_list.entries, 0..) |entry, index| {
        uris[index] = .{ .uri = entry.uri, .str = entry.str };
    }

    const ordered_ranges = try arena.dupe(Range, ranges);
    support_sort.stable(Range, ordered_ranges, {}, rangeLessThan);

    var all_ranges_are_empty = true;
    for (ordered_ranges) |range| {
        if (!range.isEmpty()) {
            all_ranges_are_empty = false;
            break;
        }
    }

    var edits = std.array_list.Managed(SnippetTextEdit).init(arena);
    var counts = SnippetCounts{};
    var placeholder_start_index = 1 + url_list.entries.len;

    for (ordered_ranges) |range| {
        var range_options = options;
        if (range_options.placeholder_text == null and !range.isEmpty()) {
            range_options.placeholder_text = doc.getText(range);
        }
        if (range_options.placeholder_start_index == null) {
            range_options.placeholder_start_index = if (all_ranges_are_empty) 1 else placeholder_start_index;
        }

        const snippet = try createUriListSnippet(arena, doc.uri, uris, range_options) orelse continue;
        counts.inserted_link_count += snippet.inserted_link_count;
        counts.inserted_image_count += snippet.inserted_image_count;
        counts.inserted_audio_count += snippet.inserted_audio_count;
        counts.inserted_video_count += snippet.inserted_video_count;
        placeholder_start_index += url_list.entries.len;

        try edits.append(.{ .range = range, .snippet = snippet.snippet });
    }

    const result = getSnippetLabelAndKind(counts);
    return .{
        .arena = arena_state,
        .edits = try edits.toOwnedSlice(),
        .label = result.label,
        .kind = result.kind,
    };
}

fn rangeLessThan(_: void, a: Range, b: Range) bool {
    if (a.start.line != b.start.line) return a.start.line < b.start.line;
    return a.start.character < b.start.character;
}

pub fn createUriListSnippet(
    arena: Allocator,
    document_uri: URI,
    uris: []const SnippetUri,
    options: UriListSnippetOptions,
) !?UriSnippet {
    if (uris.len == 0) return null;

    const document_dir = try document.getDocumentDir(arena, document_uri, options.workspace_folders);
    const title = if (options.placeholder_text) |text|
        (if (text.len > 0) text else "Title")
    else
        "Title";

    var inserted_link_count: usize = 0;
    var inserted_image_count: usize = 0;
    var inserted_audio_count: usize = 0;
    var inserted_video_count: usize = 0;

    var builder = SnippetBuilder.init(arena);
    var placeholder_index = options.placeholder_start_index orelse 1;

    for (uris, 0..) |uri, index| {
        const md_path = if (!options.preserve_absolute_uris)
            (try getRelativeMdPath(arena, document_dir, uri.uri)) orelse uri.str orelse try uri_mod.format(arena, uri.uri)
        else
            uri.str orelse try uri_mod.format(arena, uri.uri);

        const desired_kind = getDesiredLinkKind(uri, options);
        switch (desired_kind) {
            .link => {
                inserted_link_count += 1;
                try builder.appendText("[");
                try builder.appendPlaceholder(try escapeBrackets(arena, options.placeholder_text orelse "text"), placeholder_index);
                try builder.appendText("](");
                try builder.appendText(try escapeMarkdownLinkPath(arena, md_path));
                try builder.appendText(")");
            },
            .image => {
                inserted_image_count += 1;
                try builder.appendText("![");
                try builder.appendPlaceholder(try escapeBrackets(arena, if (options.placeholder_text) |text|
                    (if (text.len > 0) text else "alt text")
                else
                    "alt text"), placeholder_index);
                try builder.appendText("](");
                try builder.appendText(try escapeMarkdownLinkPath(arena, md_path));
                try builder.appendText(")");
            },
            .video, .audio => {
                const insert_as_video = desired_kind == .video;
                if (insert_as_video) {
                    inserted_video_count += 1;
                } else {
                    inserted_audio_count += 1;
                }
                const media_snippet = if (insert_as_video)
                    options.video_snippet orelse "<video controls src=\"${src}\" title=\"${title}\"></video>"
                else
                    options.audio_snippet orelse "<audio controls src=\"${src}\" title=\"${title}\"></audio>";

                var vars = snippets.Variables.init(arena);
                try vars.put("src", md_path);
                try vars.put("title", try std.fmt.allocPrint(arena, "${{{d}:{s}}}", .{ placeholder_index, title }));
                placeholder_index += 1;
                try builder.appendRaw(try snippets.resolveSnippet(arena, media_snippet, &vars));
            },
        }

        if (index < uris.len - 1 and uris.len > 1) {
            try builder.appendText(options.separator orelse " ");
        }
    }

    return .{
        .snippet = .{ .value = try builder.toOwnedSlice() },
        .inserted_link_count = inserted_link_count,
        .inserted_image_count = inserted_image_count,
        .inserted_audio_count = inserted_audio_count,
        .inserted_video_count = inserted_video_count,
    };
}

const SnippetBuilder = struct {
    allocator: Allocator,
    list: std.ArrayList(u8),

    fn init(arena: Allocator) SnippetBuilder {
        return .{ .allocator = arena, .list = .empty };
    }

    fn appendRaw(self: *SnippetBuilder, text: []const u8) !void {
        try self.list.appendSlice(self.allocator, text);
    }

    /// `SnippetString.appendText`: escapes `$`, `}` and `\`.
    fn appendText(self: *SnippetBuilder, text: []const u8) !void {
        for (text) |ch| {
            if (ch == '$' or ch == '}' or ch == '\\') try self.list.append(self.allocator, '\\');
            try self.list.append(self.allocator, ch);
        }
    }

    /// `SnippetString.appendPlaceholder`: escapes the value, then wraps it.
    fn appendPlaceholder(self: *SnippetBuilder, text: []const u8, number: usize) !void {
        try self.list.appendSlice(self.allocator, "${");
        try self.list.print(self.allocator, "{d}", .{number});
        try self.list.append(self.allocator, ':');
        try self.appendText(text);
        try self.list.append(self.allocator, '}');
    }

    fn toOwnedSlice(self: *SnippetBuilder) ![]const u8 {
        return try self.list.toOwnedSlice(self.allocator);
    }
};

const DesiredLinkKind = enum { link, image, video, audio };

fn getDesiredLinkKind(uri: SnippetUri, options: UriListSnippetOptions) DesiredLinkKind {
    if (options.link_kind_hint) |hint| {
        switch (hint) {
            .kind => |kind| {
                if (EditKind.link.contains(kind)) return .link;
                if (EditKind.image.contains(kind)) return .image;
                if (EditKind.audio.contains(kind)) return .audio;
                if (EditKind.video.contains(kind)) return .video;
            },
            .media => {},
        }
    }

    if (uri.kind) |kind| {
        return switch (kind) {
            .video => .video,
            .audio => .audio,
            .image => .image,
        };
    }

    const extension_with_dot = uri_mod.extname(uri.uri);
    const extension = if (extension_with_dot.len > 0) extension_with_dot[1..] else "";
    var lower_buffer: [32]u8 = undefined;
    const lower = if (extension.len <= lower_buffer.len) blk: {
        for (extension, 0..) |ch, index| lower_buffer[index] = std.ascii.toLower(ch);
        break :blk lower_buffer[0..extension.len];
    } else extension;

    const media_hint = if (options.link_kind_hint) |hint| switch (hint) {
        .media => true,
        else => false,
    } else false;

    if (media_hint or mimes.mediaKindForExtension(lower) != null) {
        const kind = mimes.mediaKindForExtension(lower) orelse .image;
        return switch (kind) {
            .video => .video,
            .audio => .audio,
            .image => .image,
        };
    }

    return .link;
}

fn getRelativeMdPath(arena: Allocator, dir: ?URI, file: URI) !?[]const u8 {
    const document_dir = dir orelse return null;
    if (!std.ascii.eqlIgnoreCase(document_dir.scheme, file.scheme)) return null;
    if (!std.ascii.eqlIgnoreCase(document_dir.authority, file.authority)) return null;

    if (std.ascii.eqlIgnoreCase(file.scheme, uri_mod.Schemes.file)) {
        if (comptime @import("builtin").os.tag == .windows) {
            const dir_path = try uri_mod.nativeFsPath(arena, document_dir);
            const file_path = try uri_mod.nativeFsPath(arena, file);
            const relative = try std.fs.path.relativeAlloc(arena, ".", null, dir_path, file_path);
            for (relative) |*ch| {
                if (ch.* == '\\') ch.* = '/';
            }
            return try uri_mod.normalizePosix(arena, relative);
        }
        return try uri_mod.posixRelative(arena, document_dir.path, file.path);
    }

    return try uri_mod.posixRelative(arena, document_dir.path, file.path);
}

fn escapeMarkdownLinkPath(arena: Allocator, md_path: []const u8) ![]const u8 {
    if (!needsBracketLink(md_path)) return md_path;

    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '<');
    for (md_path) |ch| {
        if (ch == '<' or ch == '>') try out.append(arena, '\\');
        try out.append(arena, ch);
    }
    try out.append(arena, '>');
    return out.toOwnedSlice(arena);
}

fn escapeBrackets(arena: Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |ch| {
        if (ch == '[' or ch == ']') try out.append(arena, '\\');
        try out.append(arena, ch);
    }
    return out.toOwnedSlice(arena);
}

fn isWhitespaceOrControl(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c or
        ch == 0x7f or (ch >= 0x00 and ch <= 0x1f);
}

fn needsBracketLink(md_path: []const u8) bool {
    if (std.mem.startsWith(u8, md_path, "<")) return true;
    for (md_path) |ch| {
        if (isWhitespaceOrControl(ch)) return true;
    }

    var has_paren = false;
    for (md_path) |ch| {
        if (ch == '(' or ch == ')') {
            has_paren = true;
            break;
        }
    }
    if (!has_paren) return false;

    var previous: u8 = 0;
    var nesting: isize = 0;
    for (md_path) |ch| {
        if (ch == '(' and previous != '\\') {
            nesting += 1;
        } else if (ch == ')' and previous != '\\') {
            nesting -= 1;
        }
        if (nesting < 0) return true;
        previous = ch;
    }
    return nesting > 0;
}

const testing = std.testing;

test "shared: edit kinds and labels" {
    try testing.expect(EditKind.link.contains(.link));
    try testing.expect(!EditKind.link.contains(.base_link));
    try testing.expect(EditKind.base_link.contains(.link));
    try testing.expectEqualStrings("Insert Markdown Link", getSnippetLabelAndKind(.{ .inserted_link_count = 1 }).label);
    try testing.expectEqualStrings("Insert Markdown Links", getSnippetLabelAndKind(.{ .inserted_link_count = 2 }).label);
    try testing.expectEqualStrings("Insert Markdown Image", getSnippetLabelAndKind(.{ .inserted_image_count = 1 }).label);
    try testing.expectEqual(EditKind.audio, getSnippetLabelAndKind(.{ .inserted_audio_count = 1 }).kind);
}

test "shared: escaped brackets and paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("<https://www.mic(rosoft.com>", try escapeMarkdownLinkPath(arena, "https://www.mic(rosoft.com"));
    try testing.expectEqualStrings("\\[a\\[b\\]\\]", (try escapeBrackets(arena, "[a[b]]")));
}

test "shared: media snippet titles use the configured snippet" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try uri_mod.parse(arena, "file:///readme.md");
    const video_uri = try uri_mod.parse(arena, "https://example.com/cat.mp4");
    const snippet = (try createUriListSnippet(arena, document_uri, &.{.{ .uri = video_uri, .str = "https://example.com/cat.mp4" }}, .{})).?;
    try testing.expectEqualStrings(
        "<video controls src=\"https://example.com/cat.mp4\" title=\"${1:Title}\"></video>",
        snippet.snippet.value,
    );
    try testing.expectEqual(@as(usize, 1), snippet.inserted_video_count);
    try testing.expectEqual(EditKind.video, getSnippetLabelAndKind(.{ .inserted_video_count = 1 }).kind);
}

test "shared: default audio snippet and custom video/audio snippets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document_uri = try uri_mod.parse(arena, "file:///readme.md");
    const audio_uri = try uri_mod.parse(arena, "file:///clip.mp3");
    const audio = (try createUriListSnippet(arena, document_uri, &.{.{ .uri = audio_uri, .kind = .audio }}, .{})).?;
    try testing.expectEqualStrings(
        "<audio controls src=\"clip.mp3\" title=\"${1:Title}\"></audio>",
        audio.snippet.value,
    );
    try testing.expectEqual(@as(usize, 1), audio.inserted_audio_count);

    const video_uri = try uri_mod.parse(arena, "file:///movie.mp4");
    const custom_video = (try createUriListSnippet(arena, document_uri, &.{.{ .uri = video_uri, .kind = .video }}, .{
        .video_snippet = "<video src=\"${src}\" poster=\"${title}\"></video>",
        .audio_snippet = "<audio src=\"${src}\" data-title=\"${title}\"></audio>",
    })).?;
    try testing.expectEqualStrings(
        "<video src=\"movie.mp4\" poster=\"${1:Title}\"></video>",
        custom_video.snippet.value,
    );

    const custom_audio = (try createUriListSnippet(arena, document_uri, &.{.{ .uri = audio_uri, .kind = .audio }}, .{
        .video_snippet = "<video src=\"${src}\" poster=\"${title}\"></video>",
        .audio_snippet = "<audio src=\"${src}\" data-title=\"${title}\"></audio>",
    })).?;
    try testing.expectEqualStrings(
        "<audio src=\"clip.mp3\" data-title=\"${1:Title}\"></audio>",
        custom_audio.snippet.value,
    );
}
