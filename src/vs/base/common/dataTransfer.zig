// Port of `src/vs/base/common/dataTransfer.ts`.
//
// Terminal adaptation: there is no DOM `DataTransfer`, so the portable
// `VSDataTransfer` map and its mime matching rules are the boundary. The
// upstream `Promise<string>` returned by `IDataTransferItem.asString` is a
// synchronous callback here because every native clipboard item already holds
// its payload; providers that need to produce data asynchronously still use
// the callback contracts in `languages.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const IDataTransferFile = struct {
    id: []const u8,
    name: []const u8,
    uri: ?std.Uri = null,
    context: *anyopaque,
    data_fn: *const fn (context: *anyopaque, allocator: Allocator) anyerror![]u8,

    /// The caller owns the returned bytes.
    pub fn data(self: IDataTransferFile, allocator: Allocator) ![]u8 {
        return self.data_fn(self.context, allocator);
    }
};

/// A single transferable value.
///
/// `value`/`as_string_fn` replace upstream's `asString(): Thenable<string>`:
/// a string item keeps its borrowed value inline, while a host item supplies a
/// callback. `file`/`as_file_fn` mirror `asFile()`. The borrowed strings and
/// the callback context must stay alive while the item is in a data transfer.
pub const IDataTransferItem = struct {
    id: ?[]const u8 = null,
    value: ?[]const u8 = null,
    file: ?IDataTransferFile = null,
    context: ?*anyopaque = null,
    as_string_fn: ?*const fn (context: *anyopaque, allocator: Allocator) anyerror![]const u8 = null,
    as_file_fn: ?*const fn (context: *anyopaque) ?IDataTransferFile = null,

    /// The returned slice is borrowed from the item.
    pub fn asString(self: IDataTransferItem, allocator: Allocator) ![]const u8 {
        if (self.as_string_fn) |callback| {
            const context = self.context orelse return "";
            return callback(context, allocator);
        }
        return self.value orelse "";
    }

    pub fn asFile(self: IDataTransferItem) ?IDataTransferFile {
        if (self.as_file_fn) |callback| {
            return callback(self.context orelse return null);
        }
        return self.file;
    }
};

pub fn createStringDataTransferItem(value: []const u8, id: ?[]const u8) IDataTransferItem {
    return .{ .id = id, .value = value };
}

pub fn createFileDataTransferItem(
    file_name: []const u8,
    uri: ?std.Uri,
    context: *anyopaque,
    data_fn: *const fn (context: *anyopaque, allocator: Allocator) anyerror![]u8,
    id: ?[]const u8,
) IDataTransferItem {
    const file_id = id orelse file_name;
    return .{
        .id = id,
        .file = .{
            .id = file_id,
            .name = file_name,
            .uri = uri,
            .context = context,
            .data_fn = data_fn,
        },
    };
}

/// Port of `IReadonlyVSDataTransfer`. Entries are kept in insertion order and
/// mime types are normalized to lower case, matching the upstream map keys.
pub const VSDataTransfer = struct {
    allocator: Allocator,
    items: std.ArrayList(Entry),

    pub const Entry = struct {
        mime: []u8,
        item: IDataTransferItem,
    };

    pub fn init(allocator: Allocator) VSDataTransfer {
        return .{ .allocator = allocator, .items = .empty };
    }

    pub fn deinit(self: *VSDataTransfer) void {
        for (self.items.items) |entry| self.allocator.free(entry.mime);
        self.items.deinit(self.allocator);
    }

    /// Copies the map keys and item descriptors. Item payloads are borrowed,
    /// exactly as they are in the source transfer.
    pub fn clone(self: *const VSDataTransfer, allocator: Allocator) !VSDataTransfer {
        var result = VSDataTransfer.init(allocator);
        errdefer result.deinit();
        for (self.items.items) |entry| {
            const mime = try allocator.dupe(u8, entry.mime);
            errdefer allocator.free(mime);
            try result.items.append(allocator, .{ .mime = mime, .item = entry.item });
        }
        return result;
    }

    /// Upstream `size` counts distinct mime types, not individual entries.
    pub fn size(self: *const VSDataTransfer) usize {
        var count: usize = 0;
        for (self.items.items, 0..) |entry, index| {
            var seen = false;
            for (self.items.items[0..index]) |previous| {
                if (std.mem.eql(u8, previous.mime, entry.mime)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) count += 1;
        }
        return count;
    }

    pub fn has(self: *const VSDataTransfer, mime_type: []const u8) bool {
        for (self.items.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.mime, mime_type)) return true;
        }
        return false;
    }

    /// Wildcard matching, including the special `files` mime type.
    pub fn matches(self: *const VSDataTransfer, allocator: Allocator, pattern: []const u8) bool {
        var mimes: std.ArrayList([]const u8) = .empty;
        defer mimes.deinit(allocator);
        for (self.items.items) |entry| {
            var seen = false;
            for (mimes.items) |existing| {
                if (std.mem.eql(u8, existing, entry.mime)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) mimes.append(allocator, entry.mime) catch return false;
            if (entry.item.asFile() != null) {
                var has_files = false;
                for (mimes.items) |existing| {
                    if (std.mem.eql(u8, existing, "files")) {
                        has_files = true;
                        break;
                    }
                }
                if (!has_files) mimes.append(allocator, "files") catch return false;
            }
        }
        return matchesMimeType(allocator, pattern, mimes.items);
    }

    /// First entry for an exact mime type.
    pub fn get(self: *const VSDataTransfer, mime_type: []const u8) ?IDataTransferItem {
        for (self.items.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.mime, mime_type)) return entry.item;
        }
        return null;
    }

    /// Adds an entry without replacing existing entries for the mime type.
    pub fn append(self: *VSDataTransfer, mime_type: []const u8, item: IDataTransferItem) !void {
        const normalized = try lowerAlloc(self.allocator, mime_type);
        errdefer self.allocator.free(normalized);
        try self.items.append(self.allocator, .{ .mime = normalized, .item = item });
    }

    /// Replaces all entries for a mime type with a single item.
    pub fn replace(self: *VSDataTransfer, mime_type: []const u8, item: IDataTransferItem) !void {
        self.delete(mime_type);
        try self.append(mime_type, item);
    }

    pub fn delete(self: *VSDataTransfer, mime_type: []const u8) void {
        var index: usize = 0;
        while (index < self.items.items.len) {
            if (std.ascii.eqlIgnoreCase(self.items.items[index].mime, mime_type)) {
                const removed = self.items.orderedRemove(index);
                self.allocator.free(removed.mime);
            } else {
                index += 1;
            }
        }
    }

    pub const Iterator = struct {
        items: []const Entry,
        index: usize = 0,

        pub fn next(self: *Iterator) ?struct { mime: []const u8, item: IDataTransferItem } {
            if (self.index >= self.items.len) return null;
            const entry = self.items[self.index];
            self.index += 1;
            return .{ .mime = entry.mime, .item = entry.item };
        }
    };

    pub fn entries(self: *const VSDataTransfer) Iterator {
        return .{ .items = self.items.items };
    }
};

fn lowerAlloc(allocator: Allocator, value: []const u8) ![]u8 {
    const result = try allocator.alloc(u8, value.len);
    for (value, result) |ch, *out| out.* = std.ascii.toLower(ch);
    return result;
}

/// Port of `matchesMimeType`. Patterns are normalized and may be exact,
/// `type/*`, or the special `*/*`.
pub fn matchesMimeType(allocator: Allocator, pattern: []const u8, mime_types: []const []const u8) bool {
    const normalized_pattern = lowerAlloc(allocator, pattern) catch return false;
    defer allocator.free(normalized_pattern);

    if (std.mem.eql(u8, normalized_pattern, "*/*")) return mime_types.len > 0;

    for (mime_types) |mime| {
        if (std.ascii.eqlIgnoreCase(mime, normalized_pattern)) return true;
    }

    const slash = std.mem.indexOfScalar(u8, normalized_pattern, '/') orelse return false;
    const type_ = normalized_pattern[0..slash];
    const subtype = normalized_pattern[slash + 1 ..];
    if (type_.len == 0 or subtype.len == 0) return false;
    for (type_) |ch| {
        if (!std.ascii.isAlphabetic(ch)) return false;
    }
    if (std.mem.eql(u8, subtype, "*")) {
        for (mime_types) |mime| {
            const normalized = lowerAlloc(allocator, mime) catch continue;
            defer allocator.free(normalized);
            if (normalized.len > type_.len + 1 and
                std.mem.startsWith(u8, normalized, type_) and
                normalized[type_.len] == '/')
            {
                return true;
            }
        }
        return false;
    }
    for (subtype) |ch| {
        if (!std.ascii.isAlphabetic(ch)) return false;
    }
    return false;
}

/// Port of the frozen `UriList` helper. Entries are borrowed strings.
pub const UriList = struct {
    pub fn create(allocator: Allocator, entries: []const []const u8) ![]u8 {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        for (entries, 0..) |entry, index| {
            var seen = false;
            for (entries[0..index]) |previous| {
                if (std.mem.eql(u8, previous, entry)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            if (result.items.len > 0) try result.appendSlice(allocator, "\r\n");
            try result.appendSlice(allocator, entry);
        }
        return try result.toOwnedSlice(allocator);
    }

    pub fn split(value: []const u8) std.mem.SplitIterator(u8, .sequence) {
        return std.mem.splitSequence(u8, value, "\r\n");
    }

    /// Returns the non-comment entries as slices borrowed from `value`.
    pub fn parse(allocator: Allocator, value: []const u8) ![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        errdefer result.deinit(allocator);
        var iterator = split(value);
        while (iterator.next()) |entry| {
            if (entry.len == 0 or entry[0] == '#') continue;
            try result.append(allocator, entry);
        }
        return try result.toOwnedSlice(allocator);
    }
};

test "VSDataTransfer: size counts distinct mime types and get returns the first item" {
    var transfer = VSDataTransfer.init(std.testing.allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", createStringDataTransferItem("first", null));
    try transfer.append("text/plain", createStringDataTransferItem("second", null));
    try transfer.append("text/uri-list", createStringDataTransferItem("file:///a", null));

    try std.testing.expectEqual(@as(usize, 2), transfer.size());
    try std.testing.expectEqualStrings("first", try transfer.get("text/plain").?.asString(std.testing.allocator));
    try std.testing.expect(transfer.has("TEXT/PLAIN"));
    try std.testing.expect(transfer.matches(std.testing.allocator, "text/*"));
    try std.testing.expect(transfer.matches(std.testing.allocator, "*/*"));
    try std.testing.expect(!transfer.matches(std.testing.allocator, "image/*"));
}

test "VSDataTransfer: replace and delete keep the map semantics" {
    var transfer = VSDataTransfer.init(std.testing.allocator);
    defer transfer.deinit();
    try transfer.append("text/plain", createStringDataTransferItem("old", null));
    try transfer.replace("text/plain", createStringDataTransferItem("new", null));
    try std.testing.expectEqual(@as(usize, 1), transfer.size());
    try std.testing.expectEqualStrings("new", try transfer.get("text/plain").?.asString(std.testing.allocator));
    transfer.delete("text/plain");
    try std.testing.expect(!transfer.has("text/plain"));
    try std.testing.expectEqual(@as(usize, 0), transfer.size());
}

test "UriList: create deduplicates and parse skips comments" {
    const created = try UriList.create(std.testing.allocator, &.{ "file:///a", "file:///a", "file:///b" });
    defer std.testing.allocator.free(created);
    try std.testing.expectEqualStrings("file:///a\r\nfile:///b", created);

    const parsed = try UriList.parse(std.testing.allocator, "# comment\r\nfile:///a\r\n\r\nfile:///b");
    defer std.testing.allocator.free(parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("file:///a", parsed[0]);
    try std.testing.expectEqualStrings("file:///b", parsed[1]);
}
