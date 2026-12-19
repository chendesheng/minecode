// Port of the portable path helpers in `src/vs/base/common/extpath.ts`.
//
// Terminal adaptation: POSIX paths are the primary form; Windows drive/UNC
// handling is kept where it is pure string logic (drive roots, basename rules).
const std = @import("std");
const Allocator = std.mem.Allocator;
const strings = @import("strings.zig");

pub fn toSlashes(path: []const u8, allocator: Allocator) ![]u8 {
    const result = try allocator.dupe(u8, path);
    for (result) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    return result;
}

/// Terminal path projection for a strictly nested resource. Unlike the URI
/// relativePath service, this borrows the original path instead of normalizing
/// it or manufacturing a path containing '..'.
pub fn relativeToRoot(path: []const u8, root: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, root, "/\\");
    if (trimmed.len == 0) return null;
    if (path.len <= trimmed.len + 1) return null;
    if (!std.mem.startsWith(u8, path, trimmed)) return null;
    if (path[trimmed.len] != '/' and path[trimmed.len] != '\\') return null;
    return path[trimmed.len + 1 ..];
}

pub fn getRoot(path: []const u8) []const u8 {
    if (path.len == 0) return "";
    // Windows drive letter.
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        if (path.len == 2) return path[0..2];
        return if (path[2] == '/' or path[2] == '\\') path[0..3] else path[0..2];
    }
    if (path[0] != '/') return "";
    // UNC path: //server/share/
    if (path.len >= 2 and path[1] == '/') {
        var index: usize = 2;
        var slashes: usize = 0;
        while (index < path.len) : (index += 1) {
            if (path[index] == '/') {
                slashes += 1;
                if (slashes == 2) return path[0 .. index + 1];
            }
        }
        return "/";
    }
    return "/";
}

pub fn isWindowsDriveLetter(ch: u8) bool {
    return (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z');
}

pub fn hasDriveLetter(path: []const u8, is_windows: bool) bool {
    if (!is_windows) return false;
    return path.len >= 2 and isWindowsDriveLetter(path[0]) and path[1] == ':';
}

pub fn getDriveLetter(path: []const u8, is_windows: bool) ?u8 {
    if (!hasDriveLetter(path, is_windows)) return null;
    return path[0];
}

fn normalizeSeparators(path: []const u8, allocator: Allocator) ![]u8 {
    return toSlashes(path, allocator);
}

pub fn isRootOrDriveLetter(path: []const u8, is_windows: bool) bool {
    if (is_windows) {
        if (path.len > 3) return false;
        const letter = hasDriveLetter(path, true);
        if (!letter) return false;
        return path.len == 2 or path[2] == '/' or path[2] == '\\';
    }
    return std.mem.eql(u8, path, "/");
}

pub fn removeTrailingPathSeparator(path: []const u8, allocator: Allocator, is_windows: bool) ![]u8 {
    if (path.len == 0) return allocator.dupe(u8, path);
    var end = path.len;
    while (end > 1 and (path[end - 1] == '/' or (is_windows and path[end - 1] == '\\'))) end -= 1;
    if (is_windows and end == 2 and path[1] == ':') end = 2;
    return allocator.dupe(u8, path[0..end]);
}

fn normalizePosix(allocator: Allocator, path: []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    var iterator = std.mem.splitScalar(u8, path, '/');
    while (iterator.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(allocator, part);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (path.len > 0 and path[0] == '/') try out.append(allocator, '/');
    for (parts.items, 0..) |part, index| {
        if (index > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, part);
    }
    if (out.items.len == 0 and path.len > 0 and path[0] == '/') try out.append(allocator, '/');
    return out.toOwnedSlice(allocator);
}

pub fn sanitizeFilePath(candidate: []const u8, cwd: []const u8, allocator: Allocator) ![]u8 {
    var absolute: []u8 = undefined;
    if (candidate.len == 0 or std.mem.eql(u8, candidate, ".")) {
        absolute = try allocator.dupe(u8, cwd);
    } else if (candidate[0] == '/') {
        absolute = try allocator.dupe(u8, candidate);
    } else {
        absolute = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd, candidate });
    }
    defer allocator.free(absolute);
    const normalized = try normalizePosix(allocator, absolute);
    defer allocator.free(normalized);
    return removeTrailingPathSeparator(normalized, allocator, false);
}

/// Port of `isValidBasename` from `src/vs/base/common/extpath.ts`.
pub fn isValidBasename(name: []const u8, is_windows: bool) bool {
    if (name.len == 0 or strings.trimJsWhitespace(name).len == 0) return false;

    if (is_windows) {
        for (name) |ch| {
            switch (ch) {
                '\\', '/', ':', '*', '?', '"', '<', '>', '|' => return false,
                else => {},
            }
        }
        if (isWindowsForbiddenName(name)) return false;
        if (name[name.len - 1] == '.') return false;
        if (strings.trimJsWhitespace(name).len != name.len) return false;
    } else if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return false;
    }

    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (utf16Length(name) > 255) return false;
    return true;
}

fn isWindowsForbiddenName(name: []const u8) bool {
    const stem = if (std.mem.indexOfScalar(u8, name, '.')) |dot| name[0..dot] else name;
    if (std.ascii.eqlIgnoreCase(stem, "con") or
        std.ascii.eqlIgnoreCase(stem, "prn") or
        std.ascii.eqlIgnoreCase(stem, "aux") or
        std.ascii.eqlIgnoreCase(stem, "clock$") or
        std.ascii.eqlIgnoreCase(stem, "nul"))
    {
        return true;
    }
    if (stem.len == 4 and stem[3] >= '0' and stem[3] <= '9') {
        return std.ascii.eqlIgnoreCase(stem[0..3], "lpt") or std.ascii.eqlIgnoreCase(stem[0..3], "com");
    }
    return false;
}

fn utf16Length(value: []const u8) usize {
    var length: usize = 0;
    var offset: usize = 0;
    while (offset < value.len) {
        const bytes = std.unicode.utf8ByteSequenceLength(value[offset]) catch 1;
        const end = @min(offset + bytes, value.len);
        const scalar = std.unicode.utf8Decode(value[offset..end]) catch 0xfffd;
        length += if (scalar > 0xffff) 2 else 1;
        offset = end;
    }
    return length;
}

/// Case-aware substring index, or null when absent.
pub fn indexOfPath(path: []const u8, name: []const u8, ignore_case: bool) ?usize {
    if (name.len == 0 or name.len > path.len) return null;
    var index: usize = 0;
    while (index <= path.len - name.len) : (index += 1) {
        var matches = true;
        for (path[index .. index + name.len], name) |left, right| {
            const a = if (ignore_case) std.ascii.toLower(left) else left;
            const b = if (ignore_case) std.ascii.toLower(right) else right;
            if (a != b) {
                matches = false;
                break;
            }
        }
        if (matches) return index;
    }
    return null;
}

pub const LineAndColumn = struct {
    path: []const u8,
    line: ?usize = null,
    column: ?usize = null,
    owned_path: ?[]u8 = null,

    /// Release the joined path when the input contained colon-separated path
    /// segments (for example a Windows drive prefix).
    pub fn deinit(self: *LineAndColumn, allocator: Allocator) void {
        if (self.owned_path) |path| allocator.free(path);
        self.* = undefined;
    }
};

/// Port of upstream `parseLineAndColumnAware`: every colon-separated numeric
/// segment is a line/column, and the remaining segments are rejoined into the
/// path. Numeric positions are converted to unsigned indices; validated
/// `--goto` operands only contain decimal digits. An empty path means the
/// input had no non-numeric segment and the caller must reject it.
pub fn parseLineAndColumnAware(allocator: Allocator, raw_path: []const u8) !LineAndColumn {
    var path_segments: std.ArrayList([]const u8) = .empty;
    defer path_segments.deinit(allocator);

    var line: ?usize = null;
    var column: ?usize = null;
    var segments = std.mem.splitScalar(u8, raw_path, ':');
    while (segments.next()) |segment| {
        if (jsNumber(segment)) |number| {
            const position = jsPosition(number);
            if (line == null) {
                line = position;
            } else if (column == null) {
                column = position;
            }
        } else {
            try path_segments.append(allocator, segment);
        }
    }

    var result = LineAndColumn{ .path = raw_path };
    if (path_segments.items.len > 0) {
        result.owned_path = try std.mem.join(allocator, ":", path_segments.items);
        result.path = result.owned_path.?;
    } else {
        result.path = "";
    }
    result.line = line;
    result.column = if (column) |value| value else if (line != null) 1 else null;
    return result;
}

/// JavaScript `Number(segment)` for the forms upstream accepts. Returns null
/// for non-numeric segments (the path part of the input).
fn jsNumber(segment: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, segment, " \t\n\r");
    if (trimmed.len == 0) return 0;
    if (trimmed.len > 2 and trimmed[0] == '0' and (trimmed[1] == 'x' or trimmed[1] == 'X')) {
        var value: u64 = 0;
        for (trimmed[2..]) |ch| {
            const digit = std.fmt.charToDigit(ch, 16) catch return null;
            value = std.math.mul(u64, value, 16) catch return null;
            value = std.math.add(u64, value, digit) catch return null;
        }
        return @floatFromInt(value);
    }
    const value = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (std.math.isNan(value)) return null;
    return value;
}

/// Upstream keeps a JS number. Editor positions are integral, so truncate
/// toward zero and clamp to the unsigned range used by the port.
fn jsPosition(value: f64) usize {
    if (!(value >= 0)) return 0;
    const max: f64 = @floatFromInt(std.math.maxInt(usize));
    if (value >= max) return std.math.maxInt(usize);
    return @intFromFloat(value);
}

test "extpath toSlashes and getRoot" {
    const allocator = std.testing.allocator;
    const slashes = try toSlashes("\\\\server\\share\\some\\path", allocator);
    defer allocator.free(slashes);
    try std.testing.expectEqualStrings("//server/share/some/path", slashes);
    try std.testing.expectEqualStrings("/", getRoot("/user/far"));
    try std.testing.expectEqualStrings("//server/share/", getRoot("//server/share/some/path"));
    try std.testing.expectEqualStrings("c:/", getRoot("c:/user/far"));
    try std.testing.expectEqualStrings("", getRoot("http://www"));
}

test "extpath basename validation and path index" {
    try std.testing.expect(!isValidBasename("", true));
    try std.testing.expect(!isValidBasename("", false));
    try std.testing.expect(isValidBasename("test.txt", true));
    try std.testing.expect(isValidBasename("test.txt", false));
    try std.testing.expect(!isValidBasename("/test.txt", true));
    try std.testing.expect(!isValidBasename("/test.txt", false));
    try std.testing.expect(!isValidBasename("\\test.txt", true));
    try std.testing.expect(isValidBasename("\\test.txt", false));

    // Upstream Windows invalid character and reserved-name rules.
    try std.testing.expect(!isValidBasename("aux", true));
    try std.testing.expect(!isValidBasename("Aux", true));
    try std.testing.expect(!isValidBasename("LPT0", true));
    try std.testing.expect(!isValidBasename("aux.txt", true));
    try std.testing.expect(!isValidBasename("com0.abc", true));
    try std.testing.expect(isValidBasename("LPT00", true));
    try std.testing.expect(isValidBasename("aux1", true));
    try std.testing.expect(isValidBasename("aux1.txt", true));
    try std.testing.expect(isValidBasename("aux1.aux.txt", true));
    try std.testing.expect(!isValidBasename("test.txt.", true));
    try std.testing.expect(!isValidBasename("test.txt..", true));
    try std.testing.expect(!isValidBasename("test.txt ", true));
    try std.testing.expect(!isValidBasename("test.txt\t", true));
    try std.testing.expect(!isValidBasename("tes:t.txt", true));
    try std.testing.expect(!isValidBasename("tes\"t.txt", true));
    try std.testing.expect(!isValidBasename("foo*bar", true));
    try std.testing.expect(!isValidBasename("foo?bar", true));
    try std.testing.expect(!isValidBasename("foo<bar", true));
    try std.testing.expect(!isValidBasename("foo>bar", true));
    try std.testing.expect(!isValidBasename("foo|bar", true));
    try std.testing.expect(isValidBasename("foo:bar", false));
    try std.testing.expect(isValidBasename("foo*bar", false));
    try std.testing.expect(!isValidBasename(".", false));
    try std.testing.expect(!isValidBasename("..", false));
    try std.testing.expect(!isValidBasename("   ", true));
    try std.testing.expectEqual(null, indexOfPath("/foo", "/bar", true));
    try std.testing.expectEqual(@as(?usize, 0), indexOfPath("/foo", "/FOO", true));
    try std.testing.expectEqual(@as(?usize, 10), indexOfPath("/some/long/path", "/PATH", true));
}

test "extpath parseLineAndColumnAware" {
    const allocator = std.testing.allocator;
    var plain = try parseLineAndColumnAware(allocator, "/foo/bar");
    defer plain.deinit(allocator);
    try std.testing.expectEqualStrings("/foo/bar", plain.path);
    try std.testing.expect(plain.line == null);

    var line = try parseLineAndColumnAware(allocator, "/foo/bar:33");
    defer line.deinit(allocator);
    try std.testing.expectEqualStrings("/foo/bar", line.path);
    try std.testing.expectEqual(@as(?usize, 33), line.line);
    try std.testing.expectEqual(@as(?usize, 1), line.column);

    var both = try parseLineAndColumnAware(allocator, "/foo/bar:33:34");
    defer both.deinit(allocator);
    try std.testing.expectEqualStrings("/foo/bar", both.path);
    try std.testing.expectEqual(@as(?usize, 33), both.line);
    try std.testing.expectEqual(@as(?usize, 34), both.column);

    var invalid = try parseLineAndColumnAware(allocator, "/foo/bar:abb");
    defer invalid.deinit(allocator);
    try std.testing.expectEqualStrings("/foo/bar:abb", invalid.path);
    try std.testing.expect(invalid.line == null);

    // Windows drive letters: the colon belongs to the path, not to the
    // line/column suffix.
    var windows = try parseLineAndColumnAware(allocator, "C:\\file.txt:33:34");
    defer windows.deinit(allocator);
    try std.testing.expectEqualStrings("C:\\file.txt", windows.path);
    try std.testing.expectEqual(@as(?usize, 33), windows.line);
    try std.testing.expectEqual(@as(?usize, 34), windows.column);

    // A colon inside a path is preserved when its segment is not numeric.
    var colon_path = try parseLineAndColumnAware(allocator, "foo:12:bar");
    defer colon_path.deinit(allocator);
    try std.testing.expectEqualStrings("foo:bar", colon_path.path);
    try std.testing.expectEqual(@as(?usize, 12), colon_path.line);
    try std.testing.expectEqual(@as(?usize, 1), colon_path.column);

    // Extra numeric segments are ignored, matching the upstream loop.
    var extra = try parseLineAndColumnAware(allocator, "file:1:2:3");
    defer extra.deinit(allocator);
    try std.testing.expectEqualStrings("file", extra.path);
    try std.testing.expectEqual(@as(?usize, 1), extra.line);
    try std.testing.expectEqual(@as(?usize, 2), extra.column);
}

test "extpath drive letters and roots" {
    try std.testing.expect(isWindowsDriveLetter('C'));
    try std.testing.expect(isWindowsDriveLetter('z'));
    try std.testing.expect(!isWindowsDriveLetter('1'));
    try std.testing.expect(hasDriveLetter("c:/user", true));
    try std.testing.expect(!hasDriveLetter("c:/user", false));
    try std.testing.expectEqual(@as(?u8, 'c'), getDriveLetter("c:/user", true));
    try std.testing.expect(isRootOrDriveLetter("/", false));
    try std.testing.expect(!isRootOrDriveLetter("/foo", false));
    try std.testing.expect(isRootOrDriveLetter("c:\\", true));
}

test "extpath trailing separators" {
    const allocator = std.testing.allocator;
    const trimmed = try removeTrailingPathSeparator("/foo/", allocator, false);
    defer allocator.free(trimmed);
    try std.testing.expectEqualStrings("/foo", trimmed);
    const root = try removeTrailingPathSeparator("/", allocator, false);
    defer allocator.free(root);
    try std.testing.expectEqualStrings("/", root);
    const drive = try removeTrailingPathSeparator("c:\\", allocator, true);
    defer allocator.free(drive);
    try std.testing.expectEqualStrings("c:", drive);
}

test "extpath sanitizes POSIX file paths" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { candidate: []const u8, expected: []const u8 }{
        .{ .candidate = ".", .expected = "/the/cwd" },
        .{ .candidate = "", .expected = "/the/cwd" },
        .{ .candidate = "/", .expected = "/" },
        .{ .candidate = "/folder/my.txt", .expected = "/folder/my.txt" },
        .{ .candidate = "/folder/../my", .expected = "/my" },
        .{ .candidate = "/folder/my///", .expected = "/folder/my" },
        .{ .candidate = "my.txt", .expected = "/the/cwd/my.txt" },
        .{ .candidate = "my.txt/", .expected = "/the/cwd/my.txt" },
    };
    for (cases) |case| {
        const sanitized = try sanitizeFilePath(case.candidate, "/the/cwd", allocator);
        defer allocator.free(sanitized);
        try std.testing.expectEqualStrings(case.expected, sanitized);
    }
}
