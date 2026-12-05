// Port of `src/DirTree.cc` from `@parcel/watcher` v2.5.6 (external package).
//
// Snapshot files keep upstream's text layout: a count line followed by
// `len<path><mtime_ns> <is_dir>\n` entries. `getChanges` compares a live tree
// against a snapshot and appends create/update/delete events.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const event_mod = @import("event.zig");
const EventList = event_mod.EventList;

pub const DirEntry = struct {
    path: []const u8,
    mtime_ns: i64,
    is_dir: bool,
};

pub const DirTree = struct {
    allocator: Allocator,
    entries: std.array_list.Managed(DirEntry),
    index: std.StringHashMap(usize),

    pub fn init(allocator: Allocator) DirTree {
        return .{
            .allocator = allocator,
            .entries = std.array_list.Managed(DirEntry).init(allocator),
            .index = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *DirTree) void {
        for (self.entries.items) |entry| self.allocator.free(entry.path);
        self.entries.deinit();
        self.index.deinit();
    }

    pub fn add(self: *DirTree, path: []const u8, mtime_ns: i64, is_dir: bool) !void {
        if (self.index.get(path)) |index| {
            self.entries.items[index].mtime_ns = mtime_ns;
            self.entries.items[index].is_dir = is_dir;
            return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.entries.append(.{ .path = owned, .mtime_ns = mtime_ns, .is_dir = is_dir });
        errdefer _ = self.entries.pop();
        try self.index.put(owned, self.entries.items.len - 1);
    }

    pub fn find(self: *DirTree, path: []const u8) ?*DirEntry {
        const index = self.index.get(path) orelse return null;
        return &self.entries.items[index];
    }

    pub fn update(self: *DirTree, path: []const u8, mtime_ns: i64) void {
        if (self.find(path)) |entry| entry.mtime_ns = mtime_ns;
    }

    pub fn remove(self: *DirTree, path: []const u8) void {
        const root = self.find(path) orelse return;
        const prefix = root.path;
        if (root.is_dir) {
            var index = self.entries.items.len;
            while (index > 0) {
                index -= 1;
                const candidate = self.entries.items[index].path;
                if (candidate.len > prefix.len and isSubtree(candidate, prefix)) self.removeAt(index);
            }
        }
        self.removeAt(self.index.get(prefix).?);
    }

    fn removeAt(self: *DirTree, index: usize) void {
        const removed = self.entries.swapRemove(index);
        _ = self.index.remove(removed.path);
        self.allocator.free(removed.path);
        if (index < self.entries.items.len) self.index.getPtr(self.entries.items[index].path).?.* = index;
    }

    pub fn isSubtree(path: []const u8, root: []const u8) bool {
        if (std.mem.eql(u8, path, root)) return true;
        if (!std.mem.startsWith(u8, path, root)) return false;
        if (root.len == 0) return false;
        return root[root.len - 1] == std.fs.path.sep or path[root.len] == std.fs.path.sep;
    }

    /// Adds changes relative to `snapshot` to `events`.
    pub fn getChanges(self: *DirTree, snapshot: *DirTree, events: *EventList) !void {
        for (self.entries.items) |entry| {
            if (snapshot.find(entry.path)) |old| {
                if (old.mtime_ns != entry.mtime_ns and !old.is_dir and !entry.is_dir) {
                    try events.update(entry.path);
                }
            } else {
                try events.create(entry.path);
            }
        }
        for (snapshot.entries.items) |entry| {
            if (self.find(entry.path) == null) {
                try events.remove(entry.path);
            }
        }
    }

    pub fn writeSnapshot(self: *const DirTree, io: Io, path: []const u8) !void {
        var buffer: Io.Writer.Allocating = .init(self.allocator);
        defer buffer.deinit();
        const writer = &buffer.writer;
        try writer.print("{d}\n", .{self.entries.items.len});
        for (self.entries.items) |entry| {
            try writer.print("{d}{s}{d} {d}\n", .{
                entry.path.len,
                entry.path,
                entry.mtime_ns,
                @intFromBool(entry.is_dir),
            });
        }
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = path,
            .data = buffer.written(),
        });
    }

    pub fn readSnapshot(allocator: Allocator, io: Io, path: []const u8) !DirTree {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024 * 1024));
        defer allocator.free(data);

        var tree = DirTree.init(allocator);
        errdefer tree.deinit();

        var cursor: usize = 0;
        const count = try readUnsigned(data, &cursor);
        try skipNewline(data, &cursor);
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const path_len = try readUnsigned(data, &cursor);
            if (path_len > data.len - cursor) return error.InvalidSnapshot;
            const entry_path = data[cursor .. cursor + path_len];
            cursor += path_len;
            const mtime = try readSigned(data, &cursor);
            try skipSpace(data, &cursor);
            const is_dir_value = try readUnsigned(data, &cursor);
            try skipNewline(data, &cursor);
            if (is_dir_value > 1) return error.InvalidSnapshot;
            try tree.add(entry_path, mtime, is_dir_value != 0);
        }
        return tree;
    }
};

fn readUnsigned(data: []const u8, cursor: *usize) !usize {
    var value: usize = 0;
    var digits: usize = 0;
    while (cursor.* < data.len) : (cursor.* += 1) {
        const ch = data[cursor.*];
        if (ch < '0' or ch > '9') break;
        value = std.math.mul(usize, value, 10) catch return error.InvalidSnapshot;
        value = std.math.add(usize, value, ch - '0') catch return error.InvalidSnapshot;
        digits += 1;
    }
    if (digits == 0) return error.InvalidSnapshot;
    return value;
}

fn readSigned(data: []const u8, cursor: *usize) !i64 {
    const start = cursor.*;
    if (cursor.* < data.len and data[cursor.*] == '-') cursor.* += 1;
    while (cursor.* < data.len and std.ascii.isDigit(data[cursor.*])) cursor.* += 1;
    return std.fmt.parseInt(i64, data[start..cursor.*], 10) catch error.InvalidSnapshot;
}

fn skipSpace(data: []const u8, cursor: *usize) !void {
    if (cursor.* >= data.len or data[cursor.*] != ' ') return error.InvalidSnapshot;
    cursor.* += 1;
}

fn skipNewline(data: []const u8, cursor: *usize) !void {
    if (cursor.* < data.len and data[cursor.*] == '\r') cursor.* += 1;
    if (cursor.* >= data.len or data[cursor.*] != '\n') return error.InvalidSnapshot;
    cursor.* += 1;
}

test "DirTree: snapshot roundtrip and changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..root_len];
    const snapshot_path = try std.fs.path.join(allocator, &.{ root, "snapshot" });
    defer allocator.free(snapshot_path);

    var old = DirTree.init(allocator);
    defer old.deinit();
    try old.add("/root/a", 1, false);
    try old.add("/root/dir", 1, true);
    try old.writeSnapshot(io, snapshot_path);

    var snapshot = try DirTree.readSnapshot(allocator, io, snapshot_path);
    defer snapshot.deinit();
    try std.testing.expect(snapshot.find("/root/a") != null);

    var current = DirTree.init(allocator);
    defer current.deinit();
    try current.add("/root/a", 2, false);
    try current.add("/root/b", 1, false);

    var events = EventList.init(allocator);
    defer events.deinit();
    try current.getChanges(&snapshot, &events);
    const list = try events.getEvents(allocator);
    defer allocator.free(list);
    try std.testing.expectEqual(@as(usize, 3), list.len);
}

test "DirTree frees descendants under a filesystem root on every removal" {
    var tree = DirTree.init(std.testing.allocator);
    defer tree.deinit();
    const root = if (std.fs.path.sep == '/') "/" else "C:\\";
    const child = root ++ "dir" ++ std.fs.path.sep_str ++ "child";
    for (0..256) |_| {
        try tree.add(root, 0, true);
        try tree.add(child, 1, false);
        tree.remove(root);
        try std.testing.expectEqual(@as(usize, 0), tree.entries.items.len);
        try std.testing.expectEqual(@as(u32, 0), tree.index.count());
    }
}

test "DirTree rejects out-of-range snapshot fields" {
    var index: usize = 0;
    try std.testing.expectError(error.InvalidSnapshot, readUnsigned("184467440737095516160", &index));
    index = 0;
    try std.testing.expectError(error.InvalidSnapshot, readSigned("9223372036854775808", &index));
}
