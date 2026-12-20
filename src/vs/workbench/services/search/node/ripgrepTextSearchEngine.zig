// Port of `src/vs/workbench/services/search/node/ripgrepTextSearchEngine.ts`
// for the local file-scheme text search used by the Search view.
//
// The native worker uses Pattern to produce owned file matches directly.
// The upstream argument and JSON helpers remain available to parity tests.
// Match columns and previews use UTF-8 byte offsets in decoded content.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const search = @import("../common/search.zig");
const glob = @import("../../../../base/common/glob.zig");
const ripgrep = @import("./ripgrepFileSearch.zig");

pub const TextSearchContext = search.TextSearchContext;
pub const TextSearchMatch = search.TextSearchMatch;
pub const SearchRange = search.SearchRange;

pub const Args = struct {
    allocator: Allocator,
    args: []const []const u8,

    pub fn deinit(self: *Args) void {
        for (self.args) |arg| self.allocator.free(arg);
        self.allocator.free(self.args);
    }
};

pub const ArgOptions = struct {
    threads: ?usize = null,
    /// `!`-re-included paths for an exclude-exception run.
    exclude_exceptions: ?[]const []const u8 = null,
    /// Positive exclude globs for this folder (config + user excludes).
    exclude_globs: []const []const u8 = &.{},
    /// Raw search-input include expression.
    include_pattern: []const u8 = "",
    /// Forces the symlink-loop retry to stop following links.
    ignore_symlinks: ?bool = null,
};

pub const ParsedFile = struct {
    allocator: Allocator,
    path: []u8,
    matches: []TextSearchMatch,
    contexts: []TextSearchContext,

    pub fn deinit(self: *ParsedFile) void {
        if (self.path.len > 0) self.allocator.free(self.path);
        for (self.matches) |*match| match.deinit();
        if (self.matches.len > 0) self.allocator.free(self.matches);
        for (self.contexts) |*context| context.deinit(self.allocator);
        if (self.contexts.len > 0) self.allocator.free(self.contexts);
    }
};

pub const Sink = struct {
    context: *anyopaque,
    on_file: *const fn (context: *anyopaque, file: ParsedFile) anyerror!void,
};

pub const Parser = struct {
    allocator: Allocator,
    root: []const u8,
    preview: search.PreviewOptions,
    max_results: usize,
    sink: Sink,
    json_arena: std.heap.ArenaAllocator,
    pending: std.ArrayList(u8),
    current: ?Builder = null,
    result_count: usize = 0,
    limit_hit: bool = false,
    malformed: bool = false,

    const Builder = struct {
        allocator: Allocator,
        path: []u8,
        matches: std.ArrayList(TextSearchMatch),
        contexts: std.ArrayList(TextSearchContext),
    };

    pub fn init(
        allocator: Allocator,
        root: []const u8,
        preview: search.PreviewOptions,
        max_results: usize,
        sink: Sink,
    ) Parser {
        return .{
            .allocator = allocator,
            .root = root,
            .preview = preview,
            .max_results = max_results,
            .sink = sink,
            .json_arena = std.heap.ArenaAllocator.init(allocator),
            .pending = .empty,
        };
    }

    pub fn deinit(self: *Parser) void {
        self.discardCurrent();
        self.pending.deinit(self.allocator);
        self.json_arena.deinit();
    }

    pub fn handleData(self: *Parser, data: []const u8) !void {
        if (self.limit_hit) return;
        try self.pending.appendSlice(self.allocator, data);

        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, self.pending.items, start, '\n')) |newline| {
            var line = self.pending.items[start..newline];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            start = newline + 1;
            if (line.len > 0) try self.handleLine(line);
            if (self.limit_hit) break;
        }
        if (start == 0) return;
        const remaining = self.pending.items.len - start;
        if (remaining > 0) {
            std.mem.copyForwards(u8, self.pending.items[0..remaining], self.pending.items[start..]);
        }
        self.pending.items.len = remaining;
    }

    pub fn flush(self: *Parser) !void {
        if (self.limit_hit) return;
        const line = std.mem.trim(u8, self.pending.items, " \t\r\n");
        if (line.len > 0) try self.handleLine(line);
        self.pending.clearRetainingCapacity();
        try self.flushCurrent();
    }

    fn handleLine(self: *Parser, line: []const u8) !void {
        _ = self.json_arena.reset(.retain_capacity);
        const value = std.json.parseFromSliceLeaky(std.json.Value, self.json_arena.allocator(), line, .{
            .allocate = .alloc_always,
        }) catch {
            self.malformed = true;
            return;
        };
        if (value != .object) return;
        const type_value = value.object.get("type") orelse return;
        const kind = type_value.string;
        const data = value.object.get("data") orelse return;
        if (data != .object) return;

        if (std.mem.eql(u8, kind, "match")) {
            try self.handleMatch(data.object);
        } else if (std.mem.eql(u8, kind, "context")) {
            try self.handleContext(data.object);
        }
    }

    fn handleMatch(self: *Parser, object: std.json.ObjectMap) !void {
        const path = bytesOrTextToString(self.json_arena.allocator(), object.get("path") orelse return) orelse return;
        const lines_value = object.get("lines") orelse return;
        const full_text = bytesOrTextToString(self.json_arena.allocator(), lines_value) orelse return;
        const line_number = integerField(object, "line_number") orelse return;
        if (line_number == 0) return;

        try self.ensureCurrent(path);
        const builder = if (self.current) |*current| current else return;

        var ranges: std.ArrayList(SearchRange) = .empty;
        defer ranges.deinit(self.allocator);
        const empty_submatches = std.json.Array.init(self.json_arena.allocator());
        var submatches_value: std.json.Value = object.get("submatches") orelse .{ .array = empty_submatches };
        if (submatches_value != .array) submatches_value = .{ .array = empty_submatches };
        const submatches = submatches_value.array.items;

        var prev_match_end: usize = 0;
        var prev_match_end_col: usize = 0;
        var prev_match_end_line: usize = @intCast(line_number - 1);

        if (submatches.len == 0) {
            if (self.result_count >= self.max_results) {
                self.limit_hit = true;
                return;
            }
            self.result_count += 1;
            try ranges.append(self.allocator, .{
                .start_line_number = prev_match_end_line,
                .start_column = 0,
                .end_line_number = prev_match_end_line,
                .end_column = if (full_text.len > 0) 1 else 0,
            });
        } else {
            for (submatches) |submatch| {
                if (submatch != .object) continue;
                const start = integerField(submatch.object, "start") orelse continue;
                const end = integerField(submatch.object, "end") orelse continue;
                if (start > full_text.len or end > full_text.len or start > end) continue;
                if (self.result_count >= self.max_results) {
                    self.limit_hit = true;
                    break;
                }
                self.result_count += 1;

                const in_between = full_text[prev_match_end..start];
                const in_between_stats = numLinesAndLastLineLength(in_between);
                const start_line_number = prev_match_end_line + in_between_stats.num_lines;
                const start_col = if (in_between_stats.num_lines > 0)
                    in_between_stats.last_line_length
                else
                    in_between_stats.last_line_length + prev_match_end_col;

                const match_text = full_text[start..end];
                const stats = numLinesAndLastLineLength(match_text);
                const end_line_number = start_line_number + stats.num_lines;
                const end_col = if (stats.num_lines > 0)
                    stats.last_line_length
                else
                    stats.last_line_length + start_col;

                try ranges.append(self.allocator, .{
                    .start_line_number = start_line_number,
                    .start_column = start_col,
                    .end_line_number = end_line_number,
                    .end_column = end_col,
                });
                prev_match_end = end;
                prev_match_end_col = end_col;
                prev_match_end_line = end_line_number;
            }
        }

        if (ranges.items.len > 0) {
            const match = try TextSearchMatch.init(self.allocator, full_text, ranges.items, self.preview);
            errdefer @constCast(&match).deinit();
            try builder.matches.append(builder.allocator, match);
        }
    }

    fn handleContext(self: *Parser, object: std.json.ObjectMap) !void {
        const path = bytesOrTextToString(self.json_arena.allocator(), object.get("path") orelse return) orelse return;
        const lines_value = object.get("lines") orelse return;
        const text = bytesOrTextToString(self.json_arena.allocator(), lines_value) orelse return;
        const line_number = integerField(object, "line_number") orelse return;
        if (line_number == 0) return;
        try self.ensureCurrent(path);
        const builder = if (self.current) |*current| current else return;

        const trimmed = trimContextNewline(text);
        var iterator = std.mem.splitScalar(u8, trimmed, '\n');
        var offset: usize = 0;
        while (iterator.next()) |line| : (offset += 1) {
            try builder.contexts.append(builder.allocator, .{
                .text = try self.allocator.dupe(u8, line),
                .line_number = @intCast(line_number + offset),
            });
        }
    }

    fn ensureCurrent(self: *Parser, path: []const u8) !void {
        const normalized = stripDotSlash(path);
        if (self.current) |*current| {
            if (sameParsedPath(current.path, normalized)) return;
            try self.flushCurrent();
        }
        const copy = try self.allocator.dupe(u8, normalized);
        errdefer self.allocator.free(copy);
        for (copy) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        self.current = .{
            .allocator = self.allocator,
            .path = copy,
            .matches = .empty,
            .contexts = .empty,
        };
    }

    fn flushCurrent(self: *Parser) !void {
        var current = self.current orelse return;
        self.current = null;
        var file = ParsedFile{
            .allocator = current.allocator,
            .path = current.path,
            .matches = current.matches.toOwnedSlice(current.allocator) catch &.{},
            .contexts = current.contexts.toOwnedSlice(current.allocator) catch &.{},
        };
        current.matches.deinit(current.allocator);
        current.contexts.deinit(current.allocator);
        if (file.matches.len == 0 and file.contexts.len == 0) {
            file.deinit();
            return;
        }
        self.sink.on_file(self.sink.context, file) catch |err| return err;
    }

    fn discardCurrent(self: *Parser) void {
        var current = self.current orelse return;
        self.current = null;
        self.allocator.free(current.path);
        for (current.matches.items) |*match| match.deinit();
        current.matches.deinit(current.allocator);
        for (current.contexts.items) |*context| context.deinit(self.allocator);
        current.contexts.deinit(current.allocator);
    }
};

fn trimContextNewline(text: []const u8) []const u8 {
    if (std.mem.endsWith(u8, text, "\r\n")) return text[0 .. text.len - 2];
    if (std.mem.endsWith(u8, text, "\n")) return text[0 .. text.len - 1];
    return text;
}

/// rg reports platform separators, but the parser stores every path with `/`.
/// Compare against the stored form so matches for one file group into a single
/// result on Windows instead of one single-match result per line.
fn sameParsedPath(stored: []const u8, raw: []const u8) bool {
    if (stored.len != raw.len) return false;
    for (stored, raw) |left, right| {
        const normalized = if (right == '\\') @as(u8, '/') else right;
        if (left != normalized) return false;
    }
    return true;
}

fn stripDotSlash(path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, "./")) return path[2..];
    if (std.mem.startsWith(u8, path, ".\\")) return path[2..];
    return path;
}

const LineStats = struct {
    num_lines: usize,
    last_line_length: usize,
};

fn numLinesAndLastLineLength(text: []const u8) LineStats {
    if (text.len == 0) return .{ .num_lines = 0, .last_line_length = 0 };
    var num_lines: usize = 0;
    var last_newline: ?usize = null;
    for (text, 0..) |ch, index| {
        if (ch == '\n') {
            num_lines += 1;
            last_newline = index;
        }
    }
    const start = if (last_newline) |index| index + 1 else 0;
    return .{
        .num_lines = num_lines,
        .last_line_length = text.len - start,
    };
}

fn bytesOrTextToString(arena: Allocator, value: std.json.Value) ?[]const u8 {
    if (value != .object) return null;
    if (value.object.get("text")) |text_value| {
        if (text_value == .string) return text_value.string;
    }
    if (value.object.get("bytes")) |bytes_value| {
        if (bytes_value != .string) return null;
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(bytes_value.string) catch return null;
        const dest = arena.alloc(u8, size) catch return null;
        decoder.decode(dest, bytes_value.string) catch return null;
        return dest;
    }
    return null;
}

fn integerField(object: std.json.ObjectMap, name: []const u8) ?usize {
    const value = object.get(name) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

// ---------------------------------------------------------------------------
// Argument construction
// ---------------------------------------------------------------------------

pub fn buildArgs(
    allocator: Allocator,
    query: *const search.TextQuery,
    folder_query: search.FolderQuery,
    options: ArgOptions,
) !Args {
    var args: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (args.items) |arg| allocator.free(arg);
        args.deinit(allocator);
    }

    try push(&args, allocator, "--hidden");
    try push(&args, allocator, "--no-require-git");
    try push(&args, allocator, if (query.is_case_sensitive) "--case-sensitive" else "--ignore-case");

    const ignore_case = query.ignore_glob_case or folder_query.ignore_glob_case;
    if (ignore_case) {
        try push(&args, allocator, "--glob-case-insensitive");
        try push(&args, allocator, "--ignore-file-case-insensitive");
    }

    if (options.exclude_exceptions) |exceptions| {
        const exception_globs = try ripgrep.getExcludeExceptionGlobs(allocator, exceptions);
        defer freeStrings(allocator, exception_globs);
        for (exception_globs) |glob_value| try pushGlob(&args, allocator, glob_value);
    } else {
        try pushIncludeGlobs(&args, allocator, if (options.include_pattern.len > 0)
            options.include_pattern
        else
            query.include_pattern);
        for (options.exclude_globs) |exclude| {
            if (std.mem.startsWith(u8, exclude, "!")) continue;
            const anchored = try ripgrep.anchorGlob(allocator, exclude);
            defer allocator.free(anchored);
            const prefixed = try std.fmt.allocPrint(allocator, "!{s}", .{anchored});
            defer allocator.free(prefixed);
            try pushGlob(&args, allocator, prefixed);
        }
    }

    if (query.max_file_size) |limit| {
        try push(&args, allocator, "--max-filesize");
        try push(&args, allocator, try std.fmt.allocPrint(allocator, "{d}", .{limit}));
    }

    const disregard_ignore = folder_query.disregard_ignore_files orelse !query.settings.use_ignore_files;
    const disregard_parent = folder_query.disregard_parent_ignore_files orelse !query.settings.use_parent_ignore_files;
    const disregard_global = folder_query.disregard_global_ignore_files orelse !query.settings.use_global_ignore_files;
    if (options.exclude_exceptions != null or disregard_ignore) {
        try push(&args, allocator, "--no-ignore");
    } else if (disregard_parent) {
        try push(&args, allocator, "--no-ignore-parent");
    }

    const follow = folder_query.ignore_symlinks orelse options.ignore_symlinks orelse !query.settings.follow_symlinks;
    if (!follow) try push(&args, allocator, "--follow");

    if (options.threads) |threads| {
        if (threads > 0) {
            try push(&args, allocator, "--threads");
            try push(&args, allocator, try std.fmt.allocPrint(allocator, "{d}", .{threads}));
        }
    }

    try push(&args, allocator, "--crlf");

    var pattern = try allocator.dupe(u8, query.pattern);
    errdefer allocator.free(pattern);
    var is_regex = query.is_regex;
    if (std.mem.eql(u8, pattern, "--")) {
        allocator.free(pattern);
        pattern = try allocator.dupe(u8, "\\-\\-");
        is_regex = true;
    }
    if (query.is_multiline and !is_regex) {
        const escaped = try escapeRegexLiteral(allocator, pattern);
        allocator.free(pattern);
        pattern = escaped;
        is_regex = true;
    }
    if (is_regex) {
        const converted = try unicodeEscapesToPCRE2(allocator, pattern);
        allocator.free(pattern);
        pattern = converted;
    }

    var word_pattern: ?[]u8 = null;
    defer if (word_pattern) |value| allocator.free(value);
    var search_pattern_after_dashes: ?[]const u8 = null;
    if (query.is_word_match) {
        word_pattern = try wholeWordPattern(allocator, pattern, is_regex);
        try push(&args, allocator, "--regexp");
        try push(&args, allocator, word_pattern.?);
        try push(&args, allocator, "--engine");
        try push(&args, allocator, "auto");
    } else if (is_regex) {
        try push(&args, allocator, "--engine");
        try push(&args, allocator, "auto");
        const fixed = try fixNewline(allocator, pattern);
        defer allocator.free(fixed);
        try push(&args, allocator, "--regexp");
        try push(&args, allocator, fixed);
    } else {
        search_pattern_after_dashes = pattern;
        try push(&args, allocator, "--fixed-strings");
    }

    try push(&args, allocator, "--no-config");
    if (disregard_global) try push(&args, allocator, "--no-ignore-global");

    try push(&args, allocator, "--json");
    if (query.is_multiline) try push(&args, allocator, "--multiline");
    if (query.surrounding_context > 0) {
        const count = try std.fmt.allocPrint(allocator, "{d}", .{query.surrounding_context});
        defer allocator.free(count);
        try push(&args, allocator, "--before-context");
        try push(&args, allocator, count);
        try push(&args, allocator, "--after-context");
        try push(&args, allocator, count);
    }

    try push(&args, allocator, "--");
    if (search_pattern_after_dashes) |value| try push(&args, allocator, value);
    try push(&args, allocator, ".");

    allocator.free(pattern);
    return .{ .allocator = allocator, .args = try args.toOwnedSlice(allocator) };
}

fn push(args: *std.ArrayList([]const u8), allocator: Allocator, value: []const u8) !void {
    try args.append(allocator, try allocator.dupe(u8, value));
}

fn pushGlob(args: *std.ArrayList([]const u8), allocator: Allocator, value: []const u8) !void {
    try push(args, allocator, "-g");
    try push(args, allocator, value);
}

fn freeStrings(allocator: Allocator, values: []const []const u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}

fn pushIncludeGlobs(
    args: *std.ArrayList([]const u8),
    allocator: Allocator,
    include_pattern: []const u8,
) !void {
    const pieces = try ripgrep.splitGlobList(allocator, include_pattern);
    defer freeStrings(allocator, pieces);
    if (pieces.len == 0) return;

    var double_star: std.ArrayList([]const u8) = .empty;
    defer double_star.deinit(allocator);
    var other: std.ArrayList([]const u8) = .empty;
    defer other.deinit(allocator);
    for (pieces) |piece| {
        if (piece.len == 0 or std.mem.startsWith(u8, piece, "!")) continue;
        if (std.mem.startsWith(u8, piece, "**")) {
            try double_star.append(allocator, piece);
        } else {
            try other.append(allocator, piece);
        }
    }

    if (other.items.len > 0) {
        try pushGlob(args, allocator, "!*");
        for (other.items) |include| {
            const components = try spreadGlobComponents(allocator, include);
            defer freeStrings(allocator, components);
            for (components) |component| {
                const anchored = try ripgrep.anchorGlob(allocator, component);
                defer allocator.free(anchored);
                try pushGlob(args, allocator, anchored);
            }
        }
    }
    for (double_star.items) |include| try pushGlob(args, allocator, include);
}

fn spreadGlobComponents(allocator: Allocator, value: []const u8) ![][]u8 {
    const expanded = try ripgrep.expandBraces(allocator, value);
    defer freeStrings(allocator, expanded);
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |item| allocator.free(item);
        result.deinit(allocator);
    }
    for (expanded) |glob_value| {
        const segments = try ripgrep.splitGlobAware(allocator, glob_value, '/');
        defer freeStrings(allocator, segments);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(allocator);
        for (segments, 0..) |segment, index| {
            if (index > 0) try joined.append(allocator, '/');
            try joined.appendSlice(allocator, segment);
            try result.append(allocator, try allocator.dupe(u8, joined.items));
        }
        const everything = try std.fmt.allocPrint(allocator, "{s}/**", .{glob_value});
        defer allocator.free(everything);
        try result.append(allocator, try allocator.dupe(u8, everything));
    }
    return result.toOwnedSlice(allocator);
}

fn escapeRegexLiteral(allocator: Allocator, pattern: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (pattern) |ch| {
        if (std.mem.indexOfScalar(u8, "\\.^$|?*+()[]{}", ch) != null) try out.append(allocator, '\\');
        try out.append(allocator, ch);
    }
    return out.toOwnedSlice(allocator);
}

fn wholeWordPattern(allocator: Allocator, pattern: []const u8, is_regex: bool) ![]u8 {
    const source = if (is_regex) try allocator.dupe(u8, pattern) else try escapeRegexLiteral(allocator, pattern);
    defer allocator.free(source);
    const needs_start = source.len > 0 and isRegexWordChar(source[0]);
    const needs_end = source.len > 0 and isRegexWordChar(source[source.len - 1]);
    if (!needs_start and !needs_end) return allocator.dupe(u8, source);
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
        if (needs_start) "\\b" else "",
        source,
        if (needs_end) "\\b" else "",
    });
}

fn isRegexWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

pub fn unicodeEscapesToPCRE2(allocator: Allocator, pattern: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < pattern.len) {
        if (pattern[index] == '\\' and index + 1 < pattern.len and pattern[index + 1] == 'u') {
            const start = index;
            index += 2;
            if (index < pattern.len and pattern[index] == '{') {
                const close = std.mem.indexOfScalarPos(u8, pattern, index + 1, '}') orelse {
                    try out.appendSlice(allocator, pattern[start..index]);
                    continue;
                };
                const digits = pattern[index + 1 .. close];
                if (digits.len == 4 and allHex(digits)) {
                    try out.appendSlice(allocator, "\\x{");
                    try out.appendSlice(allocator, digits);
                    try out.append(allocator, '}');
                    index = close + 1;
                    continue;
                }
            } else if (index + 4 <= pattern.len) {
                const digits = pattern[index .. index + 4];
                if (allHex(digits)) {
                    try out.appendSlice(allocator, "\\x{");
                    try out.appendSlice(allocator, digits);
                    try out.append(allocator, '}');
                    index += 4;
                    continue;
                }
            }
            try out.appendSlice(allocator, pattern[start..index]);
            continue;
        }
        if (pattern[index] == '\\' and index + 1 < pattern.len) {
            try out.append(allocator, pattern[index]);
            try out.append(allocator, pattern[index + 1]);
            index += 2;
            continue;
        }
        try out.append(allocator, pattern[index]);
        index += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn allHex(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// Replaces raw newlines in a regex source with `\r?\n`.
pub fn fixNewline(allocator: Allocator, pattern: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (pattern) |ch| {
        if (ch == '\n') {
            try out.appendSlice(allocator, "\\r?\\n");
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub const DisplayError = struct {
    text: []u8,
    kind: search.SearchMessageKind = .err,
};

/// Port of `rgErrorMsgForDisplay`, tolerant of rg version wording.
pub fn errorMessageForDisplay(allocator: Allocator, stderr: []const u8) ?DisplayError {
    const trimmed = std.mem.trim(u8, stderr, " \t\r\n");
    if (trimmed.len == 0) return null;
    var first: []const u8 = "";
    var regex_error = false;
    var pcre2_line: []const u8 = "";
    var line_iterator = std.mem.splitScalar(u8, trimmed, '\n');
    while (line_iterator.next()) |line| {
        const value = std.mem.trim(u8, line, " \t\r");
        if (first.len == 0 and value.len > 0) first = value;
        if (std.mem.indexOf(u8, value, "regex parse error") != null) regex_error = true;
        if (std.mem.startsWith(u8, value, "PCRE2:")) pcre2_line = value;
        if (std.mem.startsWith(u8, value, "grep config error: unknown encoding:")) {
            const encoding = std.mem.trim(u8, value["grep config error: unknown encoding:".len..], " \t");
            return .{ .text = std.fmt.allocPrint(allocator, "Unknown encoding: {s}", .{encoding}) catch return null };
        }
    }
    if (regex_error) {
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(allocator, "Regex parse error") catch return null;
        if (pcre2_line.len > 0) {
            const without = std.mem.trim(u8, pcre2_line["PCRE2:".len..], " \t");
            out.appendSlice(allocator, ": ") catch return null;
            out.appendSlice(allocator, without) catch return null;
        }
        return .{ .text = out.toOwnedSlice(allocator) catch return null };
    }
    if (std.mem.startsWith(u8, first, "error parsing glob")) {
        return .{ .text = uppercaseFirst(allocator, first) catch return null };
    }
    if (std.mem.startsWith(u8, first, "the literal")) {
        return .{ .text = uppercaseFirst(allocator, first) catch return null };
    }
    if (std.mem.startsWith(u8, first, "PCRE2: error compiling pattern")) {
        return .{ .text = allocator.dupe(u8, first) catch return null };
    }
    return .{ .text = allocator.dupe(u8, first) catch return null };
}

fn uppercaseFirst(allocator: Allocator, value: []const u8) ![]u8 {
    const result = try allocator.dupe(u8, value);
    if (result.len > 0) result[0] = std.ascii.toUpper(result[0]);
    return result;
}

// Native adaptation of the search provider. The worker sends owned ranges
// directly to the workbench. Columns are UTF-8 byte offsets in decoded text.
const pcre = @import("pcre2");
const textfile_encoding = @import("../../textfile/common/encoding.zig");

const default_match_limit: u32 = 2_000_000;
const jit_stack_initial: usize = 32 * 1024;
const jit_stack_max: usize = 512 * 1024;

/// Source-code byte frequency rank (lower = rarer) for picking two-byte SIMD
/// PackedPair anchors without biasing toward common whitespace/vowels.
const byte_freq_rank: [256]u8 = blk: {
    var table: [256]u8 = @splat(1);
    // High-frequency ASCII whitespace and lowercase letters
    const ranked = [_]struct { byte: u8, rank: u8 }{
        .{ .byte = ' ', .rank = 255 },
        .{ .byte = '\n', .rank = 250 },
        .{ .byte = '\t', .rank = 240 },
        .{ .byte = 'e', .rank = 235 },
        .{ .byte = 't', .rank = 230 },
        .{ .byte = 'a', .rank = 225 },
        .{ .byte = 'i', .rank = 220 },
        .{ .byte = 'n', .rank = 215 },
        .{ .byte = 'o', .rank = 210 },
        .{ .byte = 'r', .rank = 205 },
        .{ .byte = 's', .rank = 200 },
        .{ .byte = 'l', .rank = 190 },
        .{ .byte = 'c', .rank = 185 },
        .{ .byte = 'd', .rank = 180 },
        .{ .byte = 'u', .rank = 175 },
        .{ .byte = 'p', .rank = 170 },
        .{ .byte = 'm', .rank = 165 },
        .{ .byte = 'f', .rank = 160 },
        .{ .byte = 'g', .rank = 155 },
        .{ .byte = 'h', .rank = 150 },
        .{ .byte = 'b', .rank = 145 },
        .{ .byte = 'y', .rank = 140 },
        .{ .byte = 'v', .rank = 135 },
        .{ .byte = 'w', .rank = 130 },
        .{ .byte = 'k', .rank = 125 },
        .{ .byte = '.', .rank = 180 },
        .{ .byte = ',', .rank = 170 },
        .{ .byte = '(', .rank = 165 },
        .{ .byte = ')', .rank = 165 },
        .{ .byte = ';', .rank = 160 },
        .{ .byte = '_', .rank = 155 },
        .{ .byte = '=', .rank = 150 },
        .{ .byte = '"', .rank = 145 },
        .{ .byte = '\'', .rank = 140 },
        .{ .byte = '/', .rank = 135 },
        .{ .byte = '{', .rank = 130 },
        .{ .byte = '}', .rank = 130 },
        .{ .byte = ':', .rank = 125 },
        .{ .byte = '0', .rank = 120 },
        .{ .byte = '1', .rank = 115 },
        .{ .byte = '2', .rank = 110 },
        .{ .byte = 'x', .rank = 90 },
        .{ .byte = 'j', .rank = 70 },
        .{ .byte = 'q', .rank = 60 },
        .{ .byte = 'z', .rank = 60 },
    };
    for (ranked) |entry| table[entry.byte] = entry.rank;
    // Uppercase letters are noticeably rarer than lowercase in typical source.
    for ('A'..'Z' + 1) |ch| {
        const lower_rank = table[ch + 32];
        table[ch] = if (lower_rank > 100) lower_rank - 90 else 20;
    }
    break :blk table;
};

pub const LiteralMatcher = struct {
    needle: []u8,
    case_sensitive: bool,
    idx0: usize,
    idx1: usize,

    pub fn init(allocator: Allocator, raw: []const u8, case_sensitive: bool) !LiteralMatcher {
        std.debug.assert(raw.len > 0);
        const needle = try allocator.alloc(u8, raw.len);
        if (case_sensitive) {
            @memcpy(needle, raw);
        } else {
            for (raw, 0..) |ch, i| {
                needle[i] = std.ascii.toLower(ch);
            }
        }
        var idx0: usize = 0;
        var idx1: usize = 0;
        if (needle.len >= 2) {
            var best0: u8 = 255;
            var best1: u8 = 255;
            for (needle, 0..) |ch, i| {
                const r = if (case_sensitive) byte_freq_rank[ch] else @max(byte_freq_rank[ch], byte_freq_rank[std.ascii.toUpper(ch)]);
                if (r < best0) {
                    best1 = best0;
                    idx1 = idx0;
                    best0 = r;
                    idx0 = i;
                } else if (r < best1) {
                    best1 = r;
                    idx1 = i;
                }
            }
            if (idx0 == idx1) idx1 = if (idx0 == 0) 1 else 0;
        }
        return .{
            .needle = needle,
            .case_sensitive = case_sensitive,
            .idx0 = idx0,
            .idx1 = idx1,
        };
    }

    pub fn deinit(self: LiteralMatcher, allocator: Allocator) void {
        allocator.free(self.needle);
    }

    pub fn contains(self: *const LiteralMatcher, haystack: []const u8) bool {
        return self.find(haystack, 0) != null;
    }

    pub fn find(self: *const LiteralMatcher, haystack: []const u8, from: usize) ?usize {
        const n = self.needle.len;
        if (from + n > haystack.len) return null;
        if (n == 1) return self.findSingle(haystack, from);
        return self.findPair(haystack, from);
    }

    fn findSingle(self: *const LiteralMatcher, haystack: []const u8, from: usize) ?usize {
        const b0 = self.needle[0];
        const is_alpha = !self.case_sensitive and b0 >= 'a' and b0 <= 'z';
        var pos = from;
        const Vec = @Vector(16, u8);
        const splat0: Vec = @splat(b0);
        const case_bit: Vec = @splat(0x20);
        while (pos + 16 <= haystack.len) : (pos += 16) {
            const v: Vec = haystack[pos..][0..16].*;
            const cmp = if (is_alpha) (v | case_bit) == splat0 else v == splat0;
            if (@reduce(.Or, cmp)) {
                const mask: u16 = @bitCast(cmp);
                return pos + @ctz(mask);
            }
        }
        while (pos < haystack.len) : (pos += 1) {
            const ch = haystack[pos];
            if (is_alpha) {
                if ((ch | 0x20) == b0) return pos;
            } else {
                if (ch == b0) return pos;
            }
        }
        return null;
    }

    fn findPair(self: *const LiteralMatcher, haystack: []const u8, from: usize) ?usize {
        const n = self.needle.len;
        const idx0 = self.idx0;
        const idx1 = self.idx1;
        const b0 = self.needle[idx0];
        const b1 = self.needle[idx1];
        const alpha0 = !self.case_sensitive and b0 >= 'a' and b0 <= 'z';
        const alpha1 = !self.case_sensitive and b1 >= 'a' and b1 <= 'z';
        var pos = from;
        const Vec = @Vector(16, u8);
        const splat0: Vec = @splat(b0);
        const splat1: Vec = @splat(b1);
        const case_bit: Vec = @splat(0x20);
        while (pos + n + 15 <= haystack.len) : (pos += 16) {
            const v0: Vec = haystack[pos + idx0 ..][0..16].*;
            const v1: Vec = haystack[pos + idx1 ..][0..16].*;
            const cmp0 = if (alpha0) (v0 | case_bit) == splat0 else v0 == splat0;
            const cmp1 = if (alpha1) (v1 | case_bit) == splat1 else v1 == splat1;
            const both = cmp0 & cmp1;
            if (@reduce(.Or, both)) {
                var mask: u16 = @bitCast(both);
                while (mask != 0) {
                    const bit: usize = @ctz(mask);
                    const cand = pos + bit;
                    if (self.equalsAt(haystack[cand .. cand + n])) return cand;
                    mask &= mask - 1;
                }
            }
        }
        while (pos + n <= haystack.len) : (pos += 1) {
            const c0 = haystack[pos + idx0];
            const c1 = haystack[pos + idx1];
            const ok0 = if (alpha0) (c0 | 0x20) == b0 else c0 == b0;
            const ok1 = if (alpha1) (c1 | 0x20) == b1 else c1 == b1;
            if (ok0 and ok1 and self.equalsAt(haystack[pos .. pos + n])) return pos;
        }
        return null;
    }

    inline fn equalsAt(self: *const LiteralMatcher, slice: []const u8) bool {
        if (self.case_sensitive) return std.mem.eql(u8, slice, self.needle);
        for (slice, self.needle) |b, lower| {
            if (lower >= 'a' and lower <= 'z') {
                if ((b | 0x20) != lower) return false;
            } else {
                if (b != lower) return false;
            }
        }
        return true;
    }
};

const ByteClass = struct {
    has_nul: bool,
    has_non_ascii: bool,
};

fn classifyBytes(bytes: []const u8) ByteClass {
    var pos: usize = 0;
    const Vec = @Vector(16, u8);
    const zero: Vec = @splat(0);
    var or_acc: Vec = @splat(0);
    while (pos + 16 <= bytes.len) : (pos += 16) {
        const v: Vec = bytes[pos..][0..16].*;
        if (@reduce(.Or, v == zero)) return .{ .has_nul = true, .has_non_ascii = false };
        or_acc |= v;
    }
    var tail_or: u8 = @reduce(.Or, or_acc);
    while (pos < bytes.len) : (pos += 1) {
        const b = bytes[pos];
        if (b == 0) return .{ .has_nul = true, .has_non_ascii = false };
        tail_or |= b;
    }
    return .{ .has_nul = false, .has_non_ascii = (tail_or & 0x80) != 0 };
}

fn countNewlines(slice: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    const Vec = @Vector(16, u8);
    const nl_vec: Vec = @splat('\n');
    const ones: Vec = @splat(1);
    const zeros: Vec = @splat(0);
    while (pos + 16 <= slice.len) : (pos += 16) {
        const v: Vec = slice[pos..][0..16].*;
        const eq = v == nl_vec;
        if (@reduce(.Or, eq)) {
            const per_lane = @select(u8, eq, ones, zeros);
            count += @reduce(.Add, per_lane);
        }
    }
    while (pos < slice.len) : (pos += 1) {
        if (slice[pos] == '\n') count += 1;
    }
    return count;
}

fn isPureAscii(slice: []const u8) bool {
    for (slice) |ch| {
        if (ch >= 0x80) return false;
    }
    return true;
}

fn patternNeedsUnicode(pattern: []const u8) bool {
    if (!isPureAscii(pattern)) return true;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] != '\\' or i + 1 >= pattern.len) continue;
        const next = pattern[i + 1];
        if (next == 'p' or next == 'P' or next == 'X') return true;
        if (next == 'x' and i + 2 < pattern.len and pattern[i + 2] == '{') {
            if (std.mem.indexOfScalarPos(u8, pattern, i + 3, '}')) |close| {
                const digits = pattern[i + 3 .. close];
                const cp = std.fmt.parseInt(u32, digits, 16) catch return true;
                if (cp > 0x7F) return true;
            }
        }
        i += 1;
    }
    return false;
}

const RegexProperties = struct {
    can_match_newline: bool,
    has_boundary_assertions: bool,
};

fn analyzeRegex(pattern: []const u8) RegexProperties {
    var can_match_newline = false;
    var has_boundary_assertions = false;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const ch = pattern[i];
        if (ch == '\n' or ch == '\r') can_match_newline = true;
        if (ch == '[' and i + 1 < pattern.len) {
            if (pattern[i + 1] == '^' or pattern[i + 1] == ':') can_match_newline = true;
        }
        if (ch == '(' and i + 1 < pattern.len and pattern[i + 1] == '?') {
            if (i + 2 < pattern.len) {
                const c2 = pattern[i + 2];
                if (c2 == '<' or c2 == '=' or c2 == '!') has_boundary_assertions = true;
                if (c2 != ':' and c2 != '<' and c2 != '=' and c2 != '!' and c2 != '#') {
                    // Inline flags such as (?s) or (?i) can change dotall or newline semantics.
                    can_match_newline = true;
                }
            }
        }
        if (ch == '(' and i + 1 < pattern.len and pattern[i + 1] == '*') has_boundary_assertions = true;
        if (ch == '\\' and i + 1 < pattern.len) {
            const next = pattern[i + 1];
            switch (next) {
                's', 'W', 'D', 'H', 'V', 'n', 'r', 'R', 'v', 'f', 'x', 'u', 'o', 'c', 'p', 'P', 'X', 'C', '0'...'9' => can_match_newline = true,
                'A', 'Z', 'z', 'G' => has_boundary_assertions = true,
                else => {},
            }
            i += 1;
        }
    }
    return .{ .can_match_newline = can_match_newline, .has_boundary_assertions = has_boundary_assertions };
}

fn literalScore(slice: []const u8, case_sensitive: bool) u16 {
    var best_rank: u8 = 255;
    for (slice) |ch| {
        const r = if (case_sensitive) byte_freq_rank[ch] else @max(byte_freq_rank[std.ascii.toLower(ch)], byte_freq_rank[std.ascii.toUpper(ch)]);
        if (r < best_rank) best_rank = r;
    }
    const len_bonus: u16 = @min(@as(u16, @intCast(slice.len)), 16);
    return (@as(u16, 255 - best_rank) << 5) + len_bonus;
}

/// Conservatively extracts a guaranteed ASCII/UTF-8 literal substring that
/// must appear in every match of `pattern`, or null when none can be proven
/// safely (e.g. top-level alternation or inline flags).
fn extractRequiredLiteral(allocator: Allocator, pattern: []const u8, case_sensitive: bool) !?[]u8 {
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    var best: ?[]u8 = null;
    errdefer if (best) |b| allocator.free(b);
    var best_score: u16 = 0;

    const consider = struct {
        fn run(alloc: Allocator, cur: *std.ArrayList(u8), best_ptr: *?[]u8, best_sc: *u16, cs: bool) !void {
            if (cur.items.len == 0) {
                cur.clearRetainingCapacity();
                return;
            }
            if (!cs and !isPureAscii(cur.items)) {
                cur.clearRetainingCapacity();
                return;
            }
            // Prefer length >= 2; allow length 1 only if no multi-byte literal was found
            // and the single byte is reasonably rare (e.g., punctuation or uppercase).
            const sc = literalScore(cur.items, cs);
            const is_good = cur.items.len >= 2 or (best_ptr.* == null and cur.items.len == 1 and byte_freq_rank[cur.items[0]] < 150);
            if (is_good and (best_ptr.* == null or (best_ptr.*.?.len == 1 and cur.items.len >= 2) or sc > best_sc.*)) {
                const copy = try alloc.dupe(u8, cur.items);
                if (best_ptr.*) |old| alloc.free(old);
                best_ptr.* = copy;
                best_sc.* = sc;
            }
            cur.clearRetainingCapacity();
        }
    }.run;

    var i: usize = 0;
    while (i < pattern.len) {
        const ch = pattern[i];
        if (ch == '\\') {
            if (i + 1 >= pattern.len) break;
            const next = pattern[i + 1];
            if (next == 'Q') {
                if (best) |b| allocator.free(b);
                return null;
            }
            // Escaped ASCII punctuation in PCRE2 outside char classes is always literal.
            if (!std.ascii.isAlphanumeric(next)) {
                try current.append(allocator, next);
                i += 2;
                continue;
            }
            try consider(allocator, &current, &best, &best_score, case_sensitive);
            i += 2;
            if (next == 'x' and i < pattern.len and pattern[i] == '{') {
                if (std.mem.indexOfScalarPos(u8, pattern, i + 1, '}')) |close| i = close + 1;
            } else if ((next == 'p' or next == 'P') and i < pattern.len and pattern[i] == '{') {
                if (std.mem.indexOfScalarPos(u8, pattern, i + 1, '}')) |close| i = close + 1;
            }
            continue;
        }
        if (ch == '|') {
            // Top-level alternation means no single run is guaranteed in all branches.
            if (best) |b| allocator.free(b);
            return null;
        }
        if (ch == '?' or ch == '*') {
            if (current.items.len > 0) _ = current.pop();
            try consider(allocator, &current, &best, &best_score, case_sensitive);
            i += 1;
            if (i < pattern.len and (pattern[i] == '?' or pattern[i] == '+')) i += 1;
            continue;
        }
        if (ch == '+') {
            try consider(allocator, &current, &best, &best_score, case_sensitive);
            i += 1;
            if (i < pattern.len and (pattern[i] == '?' or pattern[i] == '+')) i += 1;
            continue;
        }
        if (ch == '{') {
            if (std.mem.indexOfScalarPos(u8, pattern, i + 1, '}')) |close| {
                const inner = pattern[i + 1 .. close];
                const is_quantifier = inner.len > 0 and std.ascii.isDigit(inner[0]);
                if (is_quantifier) {
                    if (inner[0] == '0') {
                        if (current.items.len > 0) _ = current.pop();
                    }
                    try consider(allocator, &current, &best, &best_score, case_sensitive);
                    i = close + 1;
                    if (i < pattern.len and (pattern[i] == '?' or pattern[i] == '+')) i += 1;
                    continue;
                }
            }
            try current.append(allocator, ch);
            i += 1;
            continue;
        }
        if (ch == '[') {
            try consider(allocator, &current, &best, &best_score, case_sensitive);
            i += 1;
            if (i < pattern.len and pattern[i] == '^') i += 1;
            if (i < pattern.len and pattern[i] == ']') i += 1;
            while (i < pattern.len) : (i += 1) {
                if (pattern[i] == '\\' and i + 1 < pattern.len) {
                    i += 1;
                    continue;
                }
                if (pattern[i] == '[' and i + 1 < pattern.len and pattern[i + 1] == ':') {
                    if (std.mem.indexOfPos(u8, pattern, i + 2, ":]")) |end_posix| {
                        i = end_posix + 1;
                        continue;
                    }
                }
                if (pattern[i] == ']') {
                    i += 1;
                    break;
                }
            }
            continue;
        }
        if (ch == '(') {
            try consider(allocator, &current, &best, &best_score, case_sensitive);
            if (i + 1 < pattern.len and pattern[i + 1] == '?') {
                if (i + 2 < pattern.len) {
                    const c2 = pattern[i + 2];
                    const is_group_or_assert = c2 == ':' or c2 == '=' or c2 == '!' or c2 == '<' or c2 == '>';
                    if (!is_group_or_assert) {
                        // Inline modifiers like (?i) or (*...) can invalidate case sensitivity.
                        if (best) |b| allocator.free(b);
                        return null;
                    }
                }
            }
            var depth: usize = 1;
            i += 1;
            while (i < pattern.len and depth > 0) : (i += 1) {
                if (pattern[i] == '\\' and i + 1 < pattern.len) {
                    i += 1;
                    continue;
                }
                if (pattern[i] == '[') {
                    i += 1;
                    if (i < pattern.len and pattern[i] == '^') i += 1;
                    if (i < pattern.len and pattern[i] == ']') i += 1;
                    while (i < pattern.len) : (i += 1) {
                        if (pattern[i] == '\\' and i + 1 < pattern.len) {
                            i += 1;
                            continue;
                        }
                        if (pattern[i] == ']') break;
                    }
                    continue;
                }
                if (pattern[i] == '(') {
                    depth += 1;
                    if (i + 1 < pattern.len and pattern[i + 1] == '?') {
                        if (i + 2 < pattern.len) {
                            const c2 = pattern[i + 2];
                            if (c2 != ':' and c2 != '=' and c2 != '!' and c2 != '<' and c2 != '>') {
                                if (best) |b| allocator.free(b);
                                return null;
                            }
                        }
                    }
                } else if (pattern[i] == ')') {
                    depth -= 1;
                }
            }
            continue;
        }
        if (ch == '.' or ch == '^' or ch == '$' or ch == ')') {
            try consider(allocator, &current, &best, &best_score, case_sensitive);
            i += 1;
            continue;
        }
        try current.append(allocator, ch);
        i += 1;
    }
    try consider(allocator, &current, &best, &best_score, case_sensitive);
    return best;
}

pub const MatchMode = enum {
    simd_literal,
    simd_word,
    pcre_whole_file,
    pcre_prefilter_lines,
    pcre_whole_file_check_nl,
    pcre_per_line,
};

pub const Span = struct { start: usize, end: usize };

pub const MatchState = struct {
    data: *pcre.pcre2_match_data_8,
    context: *pcre.pcre2_match_context_8,
    jit_stack: ?*pcre.pcre2_jit_stack_8,

    pub fn init(pattern: *const Pattern) !MatchState {
        const data = pcre.pcre2_match_data_create_from_pattern_8(pattern.code, null) orelse return error.OutOfMemory;
        errdefer pcre.pcre2_match_data_free_8(data);
        const context = pcre.pcre2_match_context_create_8(null) orelse return error.OutOfMemory;
        errdefer pcre.pcre2_match_context_free_8(context);
        _ = pcre.pcre2_set_match_limit_8(context, default_match_limit);
        const jit_stack = pcre.pcre2_jit_stack_create_8(jit_stack_initial, jit_stack_max, null);
        if (jit_stack) |stack| {
            pcre.pcre2_jit_stack_assign_8(context, null, stack);
        }
        return .{ .data = data, .context = context, .jit_stack = jit_stack };
    }

    pub fn deinit(self: *MatchState) void {
        if (self.jit_stack) |stack| pcre.pcre2_jit_stack_free_8(stack);
        pcre.pcre2_match_context_free_8(self.context);
        pcre.pcre2_match_data_free_8(self.data);
    }

    inline fn exec(self: *MatchState, code: *pcre.pcre2_code_8, jit_ok: bool, subject: []const u8, offset: usize) c_int {
        if (jit_ok) {
            const rc = pcre.pcre2_jit_match_8(code, subject.ptr, subject.len, offset, 0, self.data, self.context);
            if (rc != pcre.PCRE2_ERROR_JIT_STACKLIMIT) return rc;
            return pcre.pcre2_match_8(code, subject.ptr, subject.len, offset, pcre.PCRE2_NO_UTF_CHECK | pcre.PCRE2_NO_JIT, self.data, self.context);
        }
        return pcre.pcre2_match_8(code, subject.ptr, subject.len, offset, pcre.PCRE2_NO_UTF_CHECK, self.data, self.context);
    }
};

pub const Pattern = struct {
    allocator: Allocator,
    code: *pcre.pcre2_code_8,
    ascii_code: ?*pcre.pcre2_code_8 = null,
    jit_ok: bool = false,
    ascii_jit_ok: bool = false,
    mode: MatchMode,
    literal: ?LiteralMatcher = null,
    word_start: bool = false,
    word_end: bool = false,
    is_multiline: bool = false,

    pub fn init(allocator: Allocator, query: *const search.TextQuery) !Pattern {
        if (query.pattern.len == 0) return error.InvalidSearchPattern;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const temp = arena.allocator();

        var pattern: []const u8 = query.pattern;
        var is_regex = query.is_regex;
        if (query.is_multiline and !is_regex) {
            pattern = try escapeRegexLiteral(temp, pattern);
            is_regex = true;
        }
        if (is_regex) {
            pattern = try unicodeEscapesToPCRE2(temp, pattern);
            if (std.mem.indexOfScalar(u8, pattern, '\n') != null) {
                pattern = try fixNewline(temp, pattern);
            }
        }
        if (query.is_word_match) pattern = try wholeWordPattern(temp, pattern, is_regex);

        var flags: u32 = pcre.PCRE2_UTF;
        if (!query.is_case_sensitive) flags |= pcre.PCRE2_CASELESS;
        const regex_like = is_regex or query.is_word_match;
        if (regex_like) {
            flags |= pcre.PCRE2_UCP | pcre.PCRE2_MULTILINE;
        } else {
            flags |= pcre.PCRE2_LITERAL;
        }

        const cctx = pcre.pcre2_compile_context_create_8(null) orelse return error.OutOfMemory;
        defer pcre.pcre2_compile_context_free_8(cctx);
        _ = pcre.pcre2_set_newline_8(cctx, pcre.PCRE2_NEWLINE_ANYCRLF);

        var err: c_int = 0;
        var offset: usize = 0;
        const code = pcre.pcre2_compile_8(pattern.ptr, pattern.len, flags, &err, &offset, cctx) orelse return error.InvalidSearchPattern;
        errdefer pcre.pcre2_code_free_8(code);

        var ascii_code: ?*pcre.pcre2_code_8 = null;
        if (!patternNeedsUnicode(pattern)) {
            const ascii_flags: u32 = (flags & ~(pcre.PCRE2_UTF | pcre.PCRE2_UCP));
            ascii_code = pcre.pcre2_compile_8(pattern.ptr, pattern.len, ascii_flags, &err, &offset, cctx);
        }
        errdefer if (ascii_code) |ac| pcre.pcre2_code_free_8(ac);

        const has_cr_or_lf = std.mem.indexOfAny(u8, query.pattern, "\r\n") != null;
        var literal: ?LiteralMatcher = null;
        errdefer if (literal) |lit| lit.deinit(allocator);

        var mode: MatchMode = .pcre_per_line;
        var word_start = false;
        var word_end = false;

        if (!is_regex and !query.is_word_match and !has_cr_or_lf and (query.is_case_sensitive or isPureAscii(query.pattern))) {
            literal = try LiteralMatcher.init(allocator, query.pattern, query.is_case_sensitive);
            mode = .simd_literal;
        } else if (!is_regex and query.is_word_match and !has_cr_or_lf and isPureAscii(query.pattern)) {
            literal = try LiteralMatcher.init(allocator, query.pattern, query.is_case_sensitive);
            word_start = isRegexWordChar(query.pattern[0]);
            word_end = isRegexWordChar(query.pattern[query.pattern.len - 1]);
            mode = .simd_word;
        } else {
            if (is_regex and !query.is_word_match) {
                if (try extractRequiredLiteral(temp, pattern, query.is_case_sensitive)) |req| {
                    literal = try LiteralMatcher.init(allocator, req, query.is_case_sensitive);
                }
            }
            if (query.is_multiline) {
                mode = .pcre_whole_file;
            } else {
                const props = analyzeRegex(pattern);
                if (!props.can_match_newline and !props.has_boundary_assertions) {
                    mode = .pcre_whole_file;
                } else if (literal != null) {
                    mode = .pcre_prefilter_lines;
                } else if (!props.has_boundary_assertions) {
                    mode = .pcre_whole_file_check_nl;
                } else {
                    mode = .pcre_per_line;
                }
            }
        }

        return .{
            .allocator = allocator,
            .code = code,
            .ascii_code = ascii_code,
            .mode = mode,
            .literal = literal,
            .word_start = word_start,
            .word_end = word_end,
            .is_multiline = query.is_multiline,
        };
    }

    pub fn deinit(self: Pattern) void {
        if (self.literal) |lit| lit.deinit(self.allocator);
        if (self.ascii_code) |ac| pcre.pcre2_code_free_8(ac);
        pcre.pcre2_code_free_8(self.code);
    }

    pub fn prepare(self: *Pattern) void {
        // pcre2_jit_compile compiles native machine code once on the coordinator
        // thread before parallel workers share the immutable pcre2_code_8.
        self.jit_ok = pcre.pcre2_jit_compile_8(self.code, pcre.PCRE2_JIT_COMPLETE) == 0;
        if (self.ascii_code) |ac| {
            self.ascii_jit_ok = pcre.pcre2_jit_compile_8(ac, pcre.PCRE2_JIT_COMPLETE) == 0;
        }
    }

    fn scanSimdLiteral(
        lit: *const LiteralMatcher,
        spans_alloc: Allocator,
        subject: []const u8,
        spans: *std.ArrayList(Span),
        limit: usize,
        cancelled: *std.atomic.Value(bool),
    ) !void {
        const n = lit.needle.len;
        var pos: usize = 0;
        while (spans.items.len < limit) {
            if (cancelled.load(.acquire)) return error.Canceled;
            const found = lit.find(subject, pos) orelse break;
            try spans.append(spans_alloc, .{ .start = found, .end = found + n });
            pos = found + n;
        }
    }

    fn scanSimdWord(
        self: *const Pattern,
        lit: *const LiteralMatcher,
        spans_alloc: Allocator,
        subject: []const u8,
        spans: *std.ArrayList(Span),
        limit: usize,
        cancelled: *std.atomic.Value(bool),
    ) !void {
        const n = lit.needle.len;
        var pos: usize = 0;
        while (spans.items.len < limit) {
            if (cancelled.load(.acquire)) return error.Canceled;
            const found = lit.find(subject, pos) orelse break;
            const end = found + n;
            if (self.word_start and found > 0) {
                const prev = subject[found - 1];
                if (prev >= 0x80) return error.NeedPcreFallback;
                if (isRegexWordChar(prev)) {
                    pos = found + 1;
                    continue;
                }
            }
            if (self.word_end and end < subject.len) {
                const next = subject[end];
                if (next >= 0x80) return error.NeedPcreFallback;
                if (isRegexWordChar(next)) {
                    pos = found + 1;
                    continue;
                }
            }
            try spans.append(spans_alloc, .{ .start = found, .end = end });
            pos = end;
        }
    }

    fn scanPcreSlice(
        state: *MatchState,
        code: *pcre.pcre2_code_8,
        jit_ok: bool,
        spans_alloc: Allocator,
        subject: []const u8,
        base: usize,
        spans: *std.ArrayList(Span),
        limit: usize,
        cancelled: *std.atomic.Value(bool),
    ) !void {
        var offset: usize = 0;
        while (offset <= subject.len and spans.items.len < limit) {
            if (cancelled.load(.acquire)) return error.Canceled;
            const rc = state.exec(code, jit_ok, subject, offset);
            if (rc == pcre.PCRE2_ERROR_NOMATCH) break;
            if (rc == pcre.PCRE2_ERROR_MATCHLIMIT) return error.MatchLimitExceeded;
            if (rc < 0) return error.RegexMatchFailed;
            const pair = pcre.pcre2_get_ovector_pointer_8(state.data);
            const m0 = pair[0];
            const m1 = pair[1];
            try spans.append(spans_alloc, .{ .start = base + m0, .end = base + m1 });
            offset = m1;
            if (m0 == m1) {
                if (offset == subject.len) break;
                const ch = subject[offset];
                if (ch < 0x80) {
                    offset += if (ch == '\r' and offset + 1 < subject.len and subject[offset + 1] == '\n') 2 else 1;
                } else {
                    offset += std.unicode.utf8ByteSequenceLength(ch) catch return error.InvalidUtf8;
                }
            }
        }
    }

    fn scanPcreWholeCheckNewline(
        state: *MatchState,
        code: *pcre.pcre2_code_8,
        jit_ok: bool,
        spans_alloc: Allocator,
        subject: []const u8,
        spans: *std.ArrayList(Span),
        limit: usize,
        cancelled: *std.atomic.Value(bool),
    ) !void {
        var offset: usize = 0;
        while (offset <= subject.len and spans.items.len < limit) {
            if (cancelled.load(.acquire)) return error.Canceled;
            const rc = state.exec(code, jit_ok, subject, offset);
            if (rc == pcre.PCRE2_ERROR_NOMATCH) break;
            if (rc == pcre.PCRE2_ERROR_MATCHLIMIT) return error.MatchLimitExceeded;
            if (rc < 0) return error.RegexMatchFailed;
            const pair = pcre.pcre2_get_ovector_pointer_8(state.data);
            const m0 = pair[0];
            const m1 = pair[1];
            if (m1 > m0 and std.mem.indexOfAny(u8, subject[m0..m1], "\r\n") != null) {
                // Single-line match spilled across a newline: re-scan just the line around m0.
                const line_start = if (std.mem.lastIndexOfScalar(u8, subject[0..m0], '\n')) |nl| nl + 1 else 0;
                const raw_end = std.mem.indexOfScalarPos(u8, subject, m0, '\n') orelse subject.len;
                const line_end = if (raw_end > line_start and subject[raw_end - 1] == '\r') raw_end - 1 else raw_end;
                try scanPcreSlice(state, code, jit_ok, spans_alloc, subject[line_start..line_end], line_start, spans, limit, cancelled);
                offset = if (raw_end < subject.len) raw_end + 1 else subject.len + 1;
                continue;
            }
            try spans.append(spans_alloc, .{ .start = m0, .end = m1 });
            offset = m1;
            if (m0 == m1) {
                if (offset == subject.len) break;
                const ch = subject[offset];
                if (ch < 0x80) {
                    offset += if (ch == '\r' and offset + 1 < subject.len and subject[offset + 1] == '\n') 2 else 1;
                } else {
                    offset += std.unicode.utf8ByteSequenceLength(ch) catch return error.InvalidUtf8;
                }
            }
        }
    }

    fn scanPcrePrefilterLines(
        state: *MatchState,
        code: *pcre.pcre2_code_8,
        jit_ok: bool,
        lit: *const LiteralMatcher,
        spans_alloc: Allocator,
        subject: []const u8,
        spans: *std.ArrayList(Span),
        limit: usize,
        cancelled: *std.atomic.Value(bool),
    ) !void {
        var pos: usize = 0;
        while (pos < subject.len and spans.items.len < limit) {
            if (cancelled.load(.acquire)) return error.Canceled;
            const hit = lit.find(subject, pos) orelse break;
            const line_start = if (std.mem.lastIndexOfScalar(u8, subject[0..hit], '\n')) |nl| nl + 1 else 0;
            const raw_end = std.mem.indexOfScalarPos(u8, subject, hit, '\n') orelse subject.len;
            const line_end = if (raw_end > line_start and subject[raw_end - 1] == '\r') raw_end - 1 else raw_end;
            try scanPcreSlice(state, code, jit_ok, spans_alloc, subject[line_start..line_end], line_start, spans, limit, cancelled);
            pos = if (raw_end < subject.len) raw_end + 1 else subject.len;
        }
    }

    fn scanPcrePerLine(
        state: *MatchState,
        code: *pcre.pcre2_code_8,
        jit_ok: bool,
        spans_alloc: Allocator,
        subject: []const u8,
        spans: *std.ArrayList(Span),
        limit: usize,
        cancelled: *std.atomic.Value(bool),
    ) !void {
        var line_start: usize = 0;
        while (line_start < subject.len and spans.items.len < limit) {
            const raw_end = std.mem.indexOfScalarPos(u8, subject, line_start, '\n') orelse subject.len;
            const line_end = if (raw_end > line_start and subject[raw_end - 1] == '\r') raw_end - 1 else raw_end;
            try scanPcreSlice(state, code, jit_ok, spans_alloc, subject[line_start..line_end], line_start, spans, limit, cancelled);
            if (raw_end == subject.len) break;
            line_start = raw_end + 1;
        }
    }

    fn scanPcre(
        self: *const Pattern,
        state: *MatchState,
        spans_alloc: Allocator,
        subject: []const u8,
        has_non_ascii: bool,
        spans: *std.ArrayList(Span),
        limit: usize,
        cancelled: *std.atomic.Value(bool),
    ) !void {
        const use_ascii = !has_non_ascii and self.ascii_code != null;
        const code = if (use_ascii) self.ascii_code.? else self.code;
        const jit_ok = if (use_ascii) self.ascii_jit_ok else self.jit_ok;
        switch (self.mode) {
            .pcre_whole_file => try scanPcreSlice(state, code, jit_ok, spans_alloc, subject, 0, spans, limit, cancelled),
            .pcre_prefilter_lines => try scanPcrePrefilterLines(state, code, jit_ok, &self.literal.?, spans_alloc, subject, spans, limit, cancelled),
            .pcre_whole_file_check_nl => try scanPcreWholeCheckNewline(state, code, jit_ok, spans_alloc, subject, spans, limit, cancelled),
            .pcre_per_line => try scanPcrePerLine(state, code, jit_ok, spans_alloc, subject, spans, limit, cancelled),
            .simd_literal, .simd_word => try scanPcreSlice(state, code, jit_ok, spans_alloc, subject, 0, spans, limit, cancelled),
        }
    }

    pub fn searchFile(self: *const Pattern, allocator: Allocator, query: *const search.TextQuery, path: []const u8, bytes: []const u8, cancelled: *std.atomic.Value(bool)) !?ParsedFile {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(allocator);
        var match_state: ?MatchState = null;
        defer if (match_state) |*ms| ms.deinit();
        return self.searchFileWithState(
            allocator,
            arena.allocator(),
            &spans,
            &match_state,
            query,
            path,
            bytes,
            query.max_results +| 1,
            cancelled,
        );
    }

    pub fn searchFileWithState(
        self: *const Pattern,
        allocator: Allocator,
        temp: Allocator,
        spans: *std.ArrayList(Span),
        match_state: *?MatchState,
        query: *const search.TextQuery,
        path: []const u8,
        bytes: []const u8,
        max_spans: usize,
        cancelled: *std.atomic.Value(bool),
    ) !?ParsedFile {
        if (bytes.len == 0 or query.pattern.len == 0 or max_spans == 0) return null;
        spans.clearRetainingCapacity();

        var text: []const u8 = bytes;
        var is_utf16 = false;
        if (bytes.len >= 2 and (bytes[0] == 0xEF or bytes[0] == 0xFF or bytes[0] == 0xFE)) {
            if (textfile_encoding.detectBOM(bytes)) |bom| {
                if (bom.encoding == .utf8_with_bom) {
                    text = bytes[bom.length..];
                } else {
                    is_utf16 = true;
                    text = (try textfile_encoding.decodeText(temp, bytes) orelse return null).text;
                }
            }
        }
        if (text.len == 0) return null;

        if ((self.mode == .simd_literal or self.mode == .simd_word) and !is_utf16) {
            const lit = &self.literal.?;
            var need_pcre_fallback = false;
            if (self.mode == .simd_literal) {
                try scanSimdLiteral(lit, allocator, text, spans, max_spans, cancelled);
            } else {
                self.scanSimdWord(lit, allocator, text, spans, max_spans, cancelled) catch |err| switch (err) {
                    error.NeedPcreFallback => {
                        need_pcre_fallback = true;
                        spans.clearRetainingCapacity();
                    },
                    else => return err,
                };
            }
            if (!need_pcre_fallback) {
                if (spans.items.len == 0) return null;
                const cls = classifyBytes(text);
                if (cls.has_nul) return null;
                if (cls.has_non_ascii and !std.unicode.utf8ValidateSlice(text)) {
                    const decoded = (try textfile_encoding.decodeText(temp, text) orelse return null).text;
                    text = decoded;
                    spans.clearRetainingCapacity();
                    if (self.mode == .simd_literal) {
                        try scanSimdLiteral(lit, allocator, text, spans, max_spans, cancelled);
                    } else {
                        self.scanSimdWord(lit, allocator, text, spans, max_spans, cancelled) catch |err| switch (err) {
                            error.NeedPcreFallback => {
                                need_pcre_fallback = true;
                                spans.clearRetainingCapacity();
                            },
                            else => return err,
                        };
                    }
                    if (!need_pcre_fallback and spans.items.len == 0) return null;
                }
            }
            if (need_pcre_fallback) {
                const cls = classifyBytes(text);
                if (cls.has_nul) return null;
                if (cls.has_non_ascii and !std.unicode.utf8ValidateSlice(text)) {
                    text = (try textfile_encoding.decodeText(temp, text) orelse return null).text;
                }
                if (match_state.* == null) match_state.* = try MatchState.init(self);
                try self.scanPcre(&match_state.*.?, allocator, text, cls.has_non_ascii, spans, max_spans, cancelled);
            }
        } else {
            if (!is_utf16) {
                if (self.literal) |*pf| {
                    if (!pf.contains(text)) return null;
                }
            }
            const cls = if (is_utf16)
                ByteClass{ .has_nul = std.mem.indexOfScalar(u8, text, 0) != null, .has_non_ascii = !isPureAscii(text) }
            else
                classifyBytes(text);
            if (cls.has_nul) return null;
            if (!is_utf16 and cls.has_non_ascii and !std.unicode.utf8ValidateSlice(text)) {
                text = (try textfile_encoding.decodeText(temp, text) orelse return null).text;
            }
            if (match_state.* == null) match_state.* = try MatchState.init(self);
            if (self.mode == .simd_literal) {
                try scanSimdLiteral(&self.literal.?, allocator, text, spans, max_spans, cancelled);
            } else if (self.mode == .simd_word) {
                self.scanSimdWord(&self.literal.?, allocator, text, spans, max_spans, cancelled) catch |err| switch (err) {
                    error.NeedPcreFallback => {
                        spans.clearRetainingCapacity();
                        try self.scanPcre(&match_state.*.?, allocator, text, cls.has_non_ascii, spans, max_spans, cancelled);
                    },
                    else => return err,
                };
            } else {
                try self.scanPcre(&match_state.*.?, allocator, text, cls.has_non_ascii, spans, max_spans, cancelled);
            }
        }

        if (spans.items.len == 0) return null;
        return buildParsedFile(allocator, temp, query, path, text, spans.items, cancelled);
    }
};

const LineCursor = struct {
    text: []const u8,
    line: usize = 0,
    pos: usize = 0,
    line_start: usize = 0,

    fn advanceTo(self: *LineCursor, target: usize) void {
        if (target <= self.pos) return;
        const segment = self.text[self.pos..target];
        const nls = countNewlines(segment);
        if (nls > 0) {
            self.line += nls;
            const last_nl = std.mem.lastIndexOfScalar(u8, segment, '\n').?;
            self.line_start = self.pos + last_nl + 1;
        }
        self.pos = target;
    }
};

fn buildParsedFile(
    allocator: Allocator,
    temp: Allocator,
    query: *const search.TextQuery,
    path: []const u8,
    text: []const u8,
    spans: []const Span,
    cancelled: *std.atomic.Value(bool),
) !?ParsedFile {
    var cursor = LineCursor{ .text = text };
    var ranges: std.ArrayList(SearchRange) = .empty;
    var first_line: usize = 0;
    var first_line_start: usize = 0;
    var last_line: usize = 0;

    var matches: std.ArrayList(TextSearchMatch) = .empty;
    errdefer {
        for (matches.items) |*m| m.deinit();
        matches.deinit(allocator);
    }
    var contexts: std.ArrayList(TextSearchContext) = .empty;
    errdefer {
        for (contexts.items) |*c| c.deinit(allocator);
        contexts.deinit(allocator);
    }
    var next_context: usize = 0;

    for (spans, 0..) |span, index| {
        if (cancelled.load(.acquire)) return error.Canceled;
        cursor.advanceTo(span.start);
        const lo = cursor.line;
        const lo_line_start = cursor.line_start;
        if (ranges.items.len == 0) {
            first_line = lo;
            first_line_start = lo_line_start;
        }
        cursor.advanceTo(span.end);
        const hi = cursor.line;
        const hi_line_start = cursor.line_start;
        last_line = hi;

        try ranges.append(temp, SearchRange.init(lo, span.start - lo_line_start, hi, span.end - hi_line_start));
        const after_line = if (std.mem.indexOfScalarPos(u8, text, span.end, '\n')) |nl| nl + 1 else text.len;
        if (index + 1 < spans.len and spans[index + 1].start < after_line) continue;

        const raw_preview = text[first_line_start..after_line];
        const preview = if (first_line != last_line and std.mem.indexOfScalar(u8, raw_preview, '\r') != null)
            try std.mem.replaceOwned(u8, temp, raw_preview, "\r\n", "\n")
        else
            raw_preview;
        try matches.ensureUnusedCapacity(allocator, 1);
        matches.appendAssumeCapacity(try TextSearchMatch.init(allocator, preview, ranges.items, query.preview));
        ranges.clearRetainingCapacity();

        if (query.surrounding_context == 0) continue;

        // Before contexts
        const min_before_line = @max(next_context, first_line -| query.surrounding_context);
        if (min_before_line < first_line) {
            const count = first_line - min_before_line;
            const slices = try temp.alloc([]const u8, count);
            var end_pos = first_line_start;
            var k: usize = count;
            while (k > 0) {
                k -= 1;
                // end_pos points right after '\n' of the previous line.
                const prev_nl_end = if (end_pos > 0 and text[end_pos - 1] == '\n') end_pos - 1 else end_pos;
                const line_start = if (prev_nl_end > 0)
                    (if (std.mem.lastIndexOfScalar(u8, text[0..prev_nl_end], '\n')) |nl| nl + 1 else 0)
                else
                    0;
                const line_end = if (prev_nl_end > line_start and text[prev_nl_end - 1] == '\r') prev_nl_end - 1 else prev_nl_end;
                slices[k] = text[line_start..line_end];
                end_pos = line_start;
            }
            for (slices, 0..) |line_slice, idx| {
                try contexts.ensureUnusedCapacity(allocator, 1);
                contexts.appendAssumeCapacity(.{
                    .line_number = min_before_line + idx + 1,
                    .text = try allocator.dupe(u8, line_slice),
                });
            }
        }

        // After contexts
        next_context = last_line + 1;
        const max_after_line = next_context +| query.surrounding_context;
        const next_hit_offset = if (index + 1 < spans.len) spans[index + 1].start else text.len;
        var ctx_start = after_line;
        while (next_context < max_after_line and ctx_start < text.len) {
            const raw_end = std.mem.indexOfScalarPos(u8, text, ctx_start, '\n') orelse text.len;
            const after_ctx = if (raw_end < text.len) raw_end + 1 else text.len;
            if (index + 1 < spans.len and next_hit_offset < after_ctx) break;
            const line_end = if (raw_end > ctx_start and text[raw_end - 1] == '\r') raw_end - 1 else raw_end;
            try contexts.ensureUnusedCapacity(allocator, 1);
            contexts.appendAssumeCapacity(.{
                .line_number = next_context + 1,
                .text = try allocator.dupe(u8, text[ctx_start..line_end]),
            });
            next_context += 1;
            ctx_start = after_ctx;
        }
    }

    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    const owned_contexts = try contexts.toOwnedSlice(allocator);
    errdefer {
        for (owned_contexts) |*c| c.deinit(allocator);
        allocator.free(owned_contexts);
    }
    return .{
        .allocator = allocator,
        .path = owned_path,
        .matches = try matches.toOwnedSlice(allocator),
        .contexts = owned_contexts,
    };
}
