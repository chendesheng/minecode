// Port of `vscode-textmate/src/onigLib.ts` (microsoft/vscode-textmate
// v9.3.2), plus the libonig-backed implementation used by this standalone
// package.
//
// Adaptation notes:
//  * `vscode-textmate` receives an `IOnigLib` from the host (normally
//    `vscode-oniguruma`). This package has no host to inject one into, so
//    `OnigLib` is a concrete libonig binding and `IOnigLib` remains available
//    for callers that provide their own scanner.
//  * vscode-oniguruma converts between the JS UTF-16 string and the UTF-8
//    bytes Oniguruma matches. `OnigString` performs the same conversion and
//    returns UTF-16 capture offsets, keeping all tokenizer indices identical
//    to the TypeScript implementation. `textmate.zig`, by contrast, exposes
//    UTF-8 byte offsets.
//  * `findNextMatchSync` returns owned capture slices; callers release them
//    with `Match.deinit`.
const std = @import("std");
const c = @import("c_onig");
const Allocator = std.mem.Allocator;

pub const OffsetEncoding = enum {
    /// Upstream `vscode-textmate` / JavaScript UTF-16 code-unit offsets.
    utf16,
    /// Native UTF-8 byte offsets directly from Oniguruma with zero UTF-16
    /// offset tables or conversions.
    utf8,
};

pub const FindOption = struct {
    pub const none: u32 = 0;
    /// `ONIG_OPTION_NOT_BEGIN_STRING`: the start is not the beginning of the
    /// string (`\A` fails).
    pub const not_begin_string: u32 = 1;
    /// `ONIG_OPTION_NOT_END_STRING`: the end is not the end of the string
    /// (`\z`/`\Z` fail).
    pub const not_end_string: u32 = 2;
    /// `ONIG_OPTION_NOT_BEGIN_POSITION`: the start position is not the
    /// beginning (`\G` fails).
    pub const not_begin_position: u32 = 4;
    pub const debug_call: u32 = 8;
};

pub const CaptureIndex = struct {
    start: usize,
    end: usize,
    length: usize,
};

pub const CaptureBuffer = struct {
    inline_buf: [32]CaptureIndex = undefined,
    slice: []CaptureIndex = &.{},
    heap_allocated: bool = false,

    pub fn deinit(self: *const CaptureBuffer, allocator: Allocator) void {
        if (self.heap_allocated) allocator.free(self.slice);
    }

    pub fn prepare(self: *CaptureBuffer, allocator: Allocator, count: usize) ![]CaptureIndex {
        if (self.heap_allocated) {
            allocator.free(self.slice);
            self.heap_allocated = false;
        }
        if (count <= self.inline_buf.len) {
            self.slice = self.inline_buf[0..count];
        } else {
            self.slice = try allocator.alloc(CaptureIndex, count);
            self.heap_allocated = true;
        }
        return self.slice;
    }

    pub fn copyFrom(self: *CaptureBuffer, allocator: Allocator, src: []const CaptureIndex) !void {
        const dst = try self.prepare(allocator, src.len);
        @memcpy(dst, src);
    }
};

pub const Match = struct {
    index: usize,
    capture_indices: []CaptureIndex,

    pub fn deinit(self: *const Match, allocator: Allocator) void {
        allocator.free(self.capture_indices);
    }
};

/// A UTF-8 string prepared for Oniguruma, with the same UTF-16/UTF-8 offset
/// maps used by `vscode-oniguruma`.
///
/// `content` is the original UTF-8 text (including the trailing `\n` the
/// tokenizer adds). All public offsets in this package are UTF-16 code units.
pub const OnigString = struct {
    allocator: Allocator,
    content: []const u8,
    utf16_len: usize,
    utf16_to_utf8: ?[]u32,
    utf8_to_utf16: ?[]u32,
    /// Non-zero unique identifier assigned by the owning `Grammar` for
    /// `OnigScanner`'s per-string match cache (matching `vscode-oniguruma`).
    /// Zero disables caching (used by standalone `OnigString.init` callers).
    id: u64 = 0,

    pub fn init(allocator: Allocator, text: []const u8) !*OnigString {
        const content = try allocator.dupe(u8, text);
        errdefer allocator.free(content);

        const built = try initBorrowed(allocator, content);
        errdefer {
            if (built.utf16_to_utf8) |map| allocator.free(map);
            if (built.utf8_to_utf16) |map| allocator.free(map);
        }

        const result = try allocator.create(OnigString);
        result.* = built;
        return result;
    }

    /// Zero-copy, zero-allocation borrowed UTF-8 view directly referencing the
    /// caller's immutable target buffer without scanning or building UTF-16
    /// offset maps. All capture/token indices are native UTF-8 byte offsets.
    pub fn initBorrowedUtf8(content: []const u8, id: u64) OnigString {
        return .{
            .allocator = undefined,
            .content = content,
            .utf16_len = content.len,
            .utf16_to_utf8 = null,
            .utf8_to_utf16 = null,
            .id = id,
        };
    }

    /// Builds an `OnigString` value that borrows `content` without copying it.
    /// Any UTF-16/UTF-8 offset maps needed for non-ASCII content are allocated
    /// with `allocator`. Do not call `deinit` on a borrowed `OnigString`.
    pub fn initBorrowed(allocator: Allocator, content: []const u8) !OnigString {
        var is_ascii = true;
        for (content) |byte| {
            if (byte >= 0x80) {
                is_ascii = false;
                break;
            }
        }
        if (is_ascii) {
            return .{
                .allocator = allocator,
                .content = content,
                .utf16_len = content.len,
                .utf16_to_utf8 = null,
                .utf8_to_utf16 = null,
            };
        }

        // For valid UTF-8, utf16_len <= content.len always holds (1-3 UTF-8
        // bytes map to 1 UTF-16 unit, 4 UTF-8 bytes map to 2 UTF-16 units), so
        // both offset maps can be built in a single UTF-8 pass.
        const utf16_to_utf8 = try allocator.alloc(u32, content.len + 1);
        errdefer allocator.free(utf16_to_utf8);
        const utf8_to_utf16 = try allocator.alloc(u32, content.len + 1);
        errdefer allocator.free(utf8_to_utf16);

        var utf16_index: usize = 0;
        var index: usize = 0;
        while (index < content.len) {
            const byte = content[index];
            if (byte < 0x80) {
                utf16_to_utf8[utf16_index] = @intCast(index);
                utf8_to_utf16[index] = @intCast(utf16_index);
                utf16_index += 1;
                index += 1;
                continue;
            }
            const sequence_length = std.unicode.utf8ByteSequenceLength(byte) catch
                return error.InvalidUtf8;
            if (index + sequence_length > content.len) return error.InvalidUtf8;
            const codepoint = std.unicode.utf8Decode(content[index .. index + sequence_length]) catch
                return error.InvalidUtf8;
            const width: usize = if (codepoint > 0xFFFF) 2 else 1;

            if (width == 2) {
                utf16_to_utf8[utf16_index] = @intCast(index);
                utf16_to_utf8[utf16_index + 1] = @intCast(index);
            } else {
                utf16_to_utf8[utf16_index] = @intCast(index);
            }

            var byte_index: usize = 0;
            while (byte_index < sequence_length) : (byte_index += 1) {
                utf8_to_utf16[index + byte_index] = @intCast(utf16_index);
            }
            utf16_index += width;
            index += sequence_length;
        }
        utf16_to_utf8[utf16_index] = @intCast(content.len);
        utf8_to_utf16[content.len] = @intCast(utf16_index);

        return .{
            .allocator = allocator,
            .content = content,
            .utf16_len = utf16_index,
            .utf16_to_utf8 = utf16_to_utf8,
            .utf8_to_utf16 = utf8_to_utf16,
        };
    }

    /// Returns a zero-allocation borrowed prefix view `0..utf16_end` sharing
    /// this string's backing bytes and offset maps. Pass a distinct `new_id`
    /// so `OnigScanner`'s per-string cache never conflates the prefix with the
    /// full line.
    pub fn prefixUtf16(self: *const OnigString, utf16_end: usize, new_id: u64) OnigString {
        const clamped_utf16 = @min(utf16_end, self.utf16_len);
        const utf8_end = self.utf16ToUtf8(clamped_utf16);
        return .{
            .allocator = self.allocator,
            .content = self.content[0..utf8_end],
            .utf16_len = clamped_utf16,
            .utf16_to_utf8 = self.utf16_to_utf8,
            .utf8_to_utf16 = self.utf8_to_utf16,
            .id = new_id,
        };
    }

    pub fn deinit(self: *OnigString) void {
        if (self.utf16_to_utf8) |map| self.allocator.free(map);
        if (self.utf8_to_utf16) |map| self.allocator.free(map);
        self.allocator.free(self.content);
        self.allocator.destroy(self);
    }

    pub fn utf16ToUtf8(self: *const OnigString, index: usize) usize {
        if (self.utf16_to_utf8) |map| {
            if (index >= self.utf16_len) return self.content.len;
            return map[index];
        }
        return @min(index, self.content.len);
    }

    pub fn utf8ToUtf16(self: *const OnigString, index: usize) usize {
        if (self.utf8_to_utf16) |map| {
            if (index >= self.content.len) return self.utf16_len;
            return map[index];
        }
        return @min(index, self.utf16_len);
    }

    /// `String.prototype.substring(start, end)` in UTF-16 coordinates.
    pub fn sliceUtf16(self: *const OnigString, start: usize, end: usize) []const u8 {
        const utf8_start = self.utf16ToUtf8(start);
        const utf8_end = self.utf16ToUtf8(end);
        if (utf8_end <= utf8_start) return self.content[utf8_start..utf8_start];
        return self.content[utf8_start..utf8_end];
    }
};

fn hasGAnchor(source: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < source.len) : (i += 1) {
        if (source[i] == '\\') {
            if (source[i + 1] == 'G') return true;
            i += 1;
        }
    }
    return false;
}

const RegexCacheEntry = struct {
    str_id: u64 = 0,
    options: u32 = 0,
    search_start: usize = 0,
    match_pos: usize = 0,
    matched: bool = false,
    has_g_anchor: bool = false,
};

/// A set of Oniguruma regexes searched in parallel, mimicking
/// `vscode-oniguruma`'s `OnigScanner` (including per-string match caching).
pub const OnigScanner = struct {
    allocator: Allocator,
    regexes: []c.OnigRegex,
    regions: []*c.OnigRegion,
    cache: []RegexCacheEntry,

    pub fn init(allocator: Allocator, sources: []const []const u8) !*OnigScanner {
        const self = try allocator.create(OnigScanner);
        errdefer allocator.destroy(self);

        const regexes = try allocator.alloc(c.OnigRegex, sources.len);
        errdefer allocator.free(regexes);
        const regions = try allocator.alloc(*c.OnigRegion, sources.len);
        errdefer allocator.free(regions);
        const cache = try allocator.alloc(RegexCacheEntry, sources.len);
        errdefer allocator.free(cache);

        var created: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < created) : (i += 1) {
                c.onig_free(regexes[i]);
                c.onig_region_free(regions[i], 1);
            }
        }

        for (sources, 0..) |source, i| {
            var regex: c.OnigRegex = null;
            var error_info: c.OnigErrorInfo = undefined;
            const status = c.onig_new(
                &regex,
                source.ptr,
                source.ptr + source.len,
                c.ONIG_OPTION_CAPTURE_GROUP,
                @ptrCast(@alignCast(c.ONIG_ENCODING_UTF8())),
                @ptrCast(@alignCast(c.ONIG_SYNTAX_RUBY())),
                &error_info,
            );
            if (status != c.ONIG_NORMAL) {
                // The system Oniguruma may be older than the one bundled by
                // vscode-oniguruma and reject a grammar pattern it cannot
                // parse. `textmate.zig` skipped such patterns; preserve that
                // resilience by installing a never-matching placeholder.
                const placeholder = "(?!)";
                var placeholder_regex: c.OnigRegex = null;
                var placeholder_error: c.OnigErrorInfo = undefined;
                const placeholder_status = c.onig_new(
                    &placeholder_regex,
                    placeholder.ptr,
                    placeholder.ptr + placeholder.len,
                    c.ONIG_OPTION_CAPTURE_GROUP,
                    @ptrCast(@alignCast(c.ONIG_ENCODING_UTF8())),
                    @ptrCast(@alignCast(c.ONIG_SYNTAX_RUBY())),
                    &placeholder_error,
                );
                if (placeholder_status != c.ONIG_NORMAL) return error.OnigCompileError;
                regexes[i] = placeholder_regex;
                cache[i] = .{ .has_g_anchor = false };
            } else {
                regexes[i] = regex;
                cache[i] = .{ .has_g_anchor = hasGAnchor(source) };
            }
            regions[i] = c.onig_region_new();
            created += 1;
        }

        self.* = .{
            .allocator = allocator,
            .regexes = regexes,
            .regions = regions,
            .cache = cache,
        };
        return self;
    }

    pub fn deinit(self: *OnigScanner) void {
        for (self.regexes, self.regions) |regex, region| {
            c.onig_free(regex);
            c.onig_region_free(region, 1);
        }
        self.allocator.free(self.cache);
        self.allocator.free(self.regexes);
        self.allocator.free(self.regions);
        self.allocator.destroy(self);
    }

    fn searchBestIndex(
        self: *OnigScanner,
        string: *const OnigString,
        start_position: usize,
        options: u32,
    ) ?usize {
        const utf8_start = string.utf16ToUtf8(start_position);
        const base = string.content.ptr;
        const end = base + string.content.len;
        const str_id = string.id;

        var best_index: ?usize = null;
        var best_utf8_start: usize = 0;

        for (self.regexes, self.regions, self.cache, 0..) |regex, region, *entry, regex_index| {
            // Mirror vscode-oniguruma's per-string match cache: for regexes
            // without `\G`, a previous search from `search_start <= utf8_start`
            // on the same string with the same options remains valid if it
            // either mismatched the rest of the string or matched at or after
            // `utf8_start` (with `region` still holding its captures).
            if (str_id != 0 and !entry.has_g_anchor and
                entry.str_id == str_id and entry.options == options and
                utf8_start >= entry.search_start)
            {
                if (!entry.matched) continue;
                if (entry.match_pos >= utf8_start) {
                    const location = entry.match_pos;
                    if (best_index == null or location < best_utf8_start) {
                        best_index = regex_index;
                        best_utf8_start = location;
                    }
                    if (location == utf8_start) break;
                    continue;
                }
            }

            const status = c.onig_search(
                regex,
                base,
                end,
                base + utf8_start,
                end,
                region,
                options,
            );
            if (status < 0) {
                if (str_id != 0 and !entry.has_g_anchor) {
                    entry.str_id = str_id;
                    entry.options = options;
                    entry.search_start = utf8_start;
                    entry.matched = false;
                }
                continue; // ONIG_MISMATCH or a search error
            }

            const location: usize = if (region.beg[0] < 0) 0 else @intCast(region.beg[0]);
            if (str_id != 0 and !entry.has_g_anchor) {
                entry.str_id = str_id;
                entry.options = options;
                entry.search_start = utf8_start;
                entry.matched = true;
                entry.match_pos = location;
            }
            if (best_index == null or location < best_utf8_start) {
                best_index = regex_index;
                best_utf8_start = location;
            }

            if (location == utf8_start) break;
        }

        return best_index;
    }

    fn fillCaptures(region: *const c.OnigRegion, string: *const OnigString, captures: []CaptureIndex) void {
        for (captures, 0..) |*capture, i| {
            const raw_start = region.beg[i];
            const raw_end = region.end[i];
            const capture_start = if (raw_start < 0) 0 else string.utf8ToUtf16(@intCast(raw_start));
            const capture_end = if (raw_end < 0) 0 else string.utf8ToUtf16(@intCast(raw_end));
            capture.* = .{
                .start = capture_start,
                .end = capture_end,
                .length = if (capture_end >= capture_start) capture_end - capture_start else 0,
            };
        }
    }

    /// Port of `OnigScanner.findNextMatchSync`. The returned captures are in
    /// UTF-16 code units and owned by the caller.
    pub fn findNextMatchSync(
        self: *OnigScanner,
        string: *const OnigString,
        start_position: usize,
        options: u32,
    ) !?Match {
        // Each regex has its own persistent OnigRegion. Allocate and convert
        // the captures only for the winning match, like the upstream scanner.
        const index = self.searchBestIndex(string, start_position, options) orelse return null;
        const region = self.regions[index];
        const captures = try self.allocator.alloc(CaptureIndex, @intCast(region.num_regs));
        fillCaptures(region, string, captures);
        return .{ .index = index, .capture_indices = captures };
    }

    /// Zero-allocation variant writing captures into a caller-owned
    /// `CaptureBuffer` (stack-backed for <= 16 capture groups).
    pub fn findNextMatchSyncInto(
        self: *OnigScanner,
        string: *const OnigString,
        start_position: usize,
        options: u32,
        out_captures: *CaptureBuffer,
    ) !?usize {
        const index = self.searchBestIndex(string, start_position, options) orelse return null;
        const region = self.regions[index];
        const captures = try out_captures.prepare(self.allocator, @intCast(region.num_regs));
        fillCaptures(region, string, captures);
        return index;
    }
};

/// Port of `IOnigLib`.
pub const IOnigLib = struct {
    context: *anyopaque,
    vtable: *const VTable,
    allocator: Allocator,

    pub const VTable = struct {
        create_onig_scanner: *const fn (context: *anyopaque, sources: []const []const u8) anyerror!*OnigScanner,
        create_onig_string: *const fn (context: *anyopaque, content: []const u8) anyerror!*OnigString,
    };

    pub fn createOnigScanner(self: IOnigLib, sources: []const []const u8) anyerror!*OnigScanner {
        return self.vtable.create_onig_scanner(self.context, sources);
    }

    pub fn createOnigString(self: IOnigLib, content: []const u8) anyerror!*OnigString {
        return self.vtable.create_onig_string(self.context, content);
    }

    pub fn isDefaultLib(self: IOnigLib) bool {
        return self.vtable == &OnigLib.default_vtable;
    }
};

/// libonig-backed `IOnigLib`.
pub const OnigLib = struct {
    allocator: Allocator,

    pub const default_vtable = IOnigLib.VTable{
        .create_onig_scanner = createOnigScanner,
        .create_onig_string = createOnigString,
    };

    pub fn init(allocator: Allocator) OnigLib {
        return .{ .allocator = allocator };
    }

    pub fn interface(self: *OnigLib) IOnigLib {
        return .{
            .context = self,
            .allocator = self.allocator,
            .vtable = &default_vtable,
        };
    }

    fn createOnigScanner(context: *anyopaque, sources: []const []const u8) anyerror!*OnigScanner {
        const self: *OnigLib = @ptrCast(@alignCast(context));
        return OnigScanner.init(self.allocator, sources);
    }

    fn createOnigString(context: *anyopaque, content: []const u8) anyerror!*OnigString {
        const self: *OnigLib = @ptrCast(@alignCast(context));
        return OnigString.init(self.allocator, content);
    }
};

pub fn disposeOnigString(string: *OnigString) void {
    string.deinit();
}

test "onig string maps utf16 offsets" {
    var lib = OnigLib.init(std.testing.allocator);
    const onig = lib.interface();
    const text = "a😀b\u{00e9}c\n";
    const string = try onig.createOnigString(text);
    defer string.deinit();

    try std.testing.expectEqual(@as(usize, 7), string.utf16_len);
    try std.testing.expectEqualStrings("😀", string.sliceUtf16(1, 3));
    try std.testing.expectEqualStrings("bé", string.sliceUtf16(3, 5));
    try std.testing.expectEqual(@as(usize, 1), string.utf16ToUtf8(2));
    try std.testing.expectEqual(@as(usize, 3), string.utf8ToUtf16(5));
}

test "onig scanner returns utf16 captures" {
    var lib = OnigLib.init(std.testing.allocator);
    const onig = lib.interface();
    const scanner = try onig.createOnigScanner(&.{"a(b)"});
    defer scanner.deinit();
    const string = try onig.createOnigString("xxab😀");
    defer string.deinit();

    const found = (try scanner.findNextMatchSync(string, 0, FindOption.none)).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), found.index);
    try std.testing.expectEqual(@as(usize, 2), found.capture_indices[0].start);
    try std.testing.expectEqual(@as(usize, 4), found.capture_indices[0].end);
    try std.testing.expectEqual(@as(usize, 3), found.capture_indices[1].start);
    try std.testing.expectEqual(@as(usize, 4), found.capture_indices[1].end);
}

test "onig scanner allocates captures only for the earliest match" {
    const allocator = std.testing.allocator;
    var lib = OnigLib.init(allocator);
    const onig = lib.interface();
    const scanner = try onig.createOnigScanner(&.{ "(z)", "(b)", "(b)" });
    defer scanner.deinit();
    const string = try onig.createOnigString("😀abz");
    defer string.deinit();
    // The first expression matches, but loses to the earlier second match.
    // The third ties and must not replace it. One allocation is sufficient.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    scanner.allocator = failing.allocator();
    defer scanner.allocator = allocator;
    const found = (try scanner.findNextMatchSync(string, 0, FindOption.none)).?;
    defer found.deinit(failing.allocator());
    try std.testing.expectEqual(@as(usize, 1), found.index);
    try std.testing.expectEqual(@as(usize, 3), found.capture_indices[1].start);
    try std.testing.expectEqual(@as(usize, 4), found.capture_indices[1].end);
}

test "onig scanner per-string cache matches uncached results including \\G and prefixUtf16" {
    const allocator = std.testing.allocator;
    var lib = OnigLib.init(allocator);
    const onig = lib.interface();
    const scanner = try onig.createOnigScanner(&.{ "never_matches", "\\Gb", "(c)", "(a)" });
    defer scanner.deinit();

    var buf: [16]u8 = undefined;
    const text = "xxaabbcc";
    @memcpy(buf[0..text.len], text);
    var string = try OnigString.initBorrowed(allocator, buf[0..text.len]);
    string.id = 42;

    var captures = CaptureBuffer{};
    defer captures.deinit(allocator);

    // At pos 0: (a) matches at 2, (c) caches at 6, never_matches caches mismatch.
    try std.testing.expectEqual(@as(?usize, 3), try scanner.findNextMatchSyncInto(&string, 0, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 2), captures.slice[0].start);

    // At pos 4: \Gb must NOT be served stale from cache and must match at 4!
    try std.testing.expectEqual(@as(?usize, 1), try scanner.findNextMatchSyncInto(&string, 4, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 4), captures.slice[0].start);

    // At pos 6: (c) hits cached match at 6 with intact capture group.
    try std.testing.expectEqual(@as(?usize, 2), try scanner.findNextMatchSyncInto(&string, 6, FindOption.none, &captures));
    try std.testing.expectEqual(@as(usize, 6), captures.slice[1].start);
    try std.testing.expectEqual(@as(usize, 7), captures.slice[1].end);

    // Prefix view with a distinct ID must not reuse the full line's cached match at 6.
    const prefix = string.prefixUtf16(4, 43);
    try std.testing.expectEqual(@as(?usize, null), try scanner.findNextMatchSyncInto(&prefix, 4, FindOption.none, &captures));
}
