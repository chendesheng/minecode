// Port of `src/linux/InotifyBackend.cc` from `@parcel/watcher` v2.5.6
// (external package).
//
// The backend owns one non-blocking inotify descriptor. Every watched
// directory gets an inotify watch; newly created directories are added
// recursively. The terminal event loop drains the descriptor via `poll`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const watcher_mod = @import("watcher.zig");
const Watcher = watcher_mod.Watcher;
const root_mod = @import("root.zig");
const WaitHandle = root_mod.WaitHandle;

comptime {
    if (builtin.os.tag != .linux) @compileError("inotify backend is Linux-only");
}

const IN_MODIFY: u32 = 0x2;
const IN_ATTRIB: u32 = 0x4;
const IN_MOVED_FROM: u32 = 0x40;
const IN_MOVED_TO: u32 = 0x80;
const IN_CREATE: u32 = 0x100;
const IN_DELETE: u32 = 0x200;
const IN_DELETE_SELF: u32 = 0x400;
const IN_MOVE_SELF: u32 = 0x800;
const IN_Q_OVERFLOW: u32 = 0x4000;
const IN_IGNORED: u32 = 0x8000;
const IN_ONLYDIR: u32 = 0x01000000;
const IN_DONT_FOLLOW: u32 = 0x02000000;
const IN_EXCL_UNLINK: u32 = 0x04000000;
const IN_ISDIR: u32 = 0x40000000;
const IN_NONBLOCK: u32 = 0x800;
const IN_CLOEXEC: u32 = 0x80000;

const WATCH_MASK = IN_MODIFY | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_DELETE_SELF |
    IN_MOVE_SELF | IN_MOVED_FROM | IN_MOVED_TO | IN_ONLYDIR | IN_DONT_FOLLOW | IN_EXCL_UNLINK;

const Binding = struct {
    wd: i32,
    path: []u8,
    watcher: *Watcher,
};

pub const Backend = struct {
    allocator: Allocator,
    io: Io,
    fd: posix.fd_t,
    bindings: std.ArrayList(Binding),
    references: std.AutoHashMap(i32, usize),
    buffer: [64 * 1024]u8 align(8) = undefined,

    pub fn init(allocator: Allocator, io: Io) !Backend {
        const rc = linux.inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.InotifyInitFailed;
        return .{
            .allocator = allocator,
            .io = io,
            .fd = @intCast(rc),
            .bindings = .empty,
            .references = .init(allocator),
        };
    }

    pub fn deinit(self: *Backend) void {
        while (self.bindings.pop()) |binding| self.releaseBinding(binding);
        self.references.deinit();
        self.bindings.deinit(self.allocator);
        std.Io.Threaded.closeFd(self.fd);
    }

    pub fn waitHandle(self: *const Backend) WaitHandle {
        return .{ .fd = self.fd };
    }

    pub fn subscribe(self: *Backend, watcher: *Watcher) !void {
        try self.watchTree(watcher, watcher.dir, true, false);
    }

    pub fn unsubscribe(self: *Backend, watcher: *Watcher) void {
        var index: usize = 0;
        while (index < self.bindings.items.len) {
            if (self.bindings.items[index].watcher == watcher) {
                const binding = self.bindings.orderedRemove(index);
                self.releaseBinding(binding);
                continue;
            }
            index += 1;
        }
    }

    fn watchTree(self: *Backend, watcher: *Watcher, path: []const u8, root: bool, emit_created: bool) !void {
        if (watcher.isCancelled()) return;
        if (!try self.addWatch(watcher, path, root)) return;

        var dir = Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            error.AccessDenied, error.PermissionDenied => if (!root) return else return err,
            else => return err,
        };
        defer dir.close(self.io);

        var iterator = dir.iterate();
        while (iterator.next(self.io) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => if (root) return err else return,
            else => return err,
        }) |entry| {
            if (watcher.isCancelled()) return;
            const child = try std.fs.path.join(self.allocator, &.{ path, entry.name });
            defer self.allocator.free(child);

            const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch continue;
            const is_dir = stat.kind == .directory;
            if (if (is_dir) watcher.ignore.isDirectoryIgnored(child) else watcher.isIgnored(child)) continue;
            if (emit_created) try watcher.recordCreate(child, mtimeNs(stat.mtime), is_dir) else try watcher.tree.add(child, mtimeNs(stat.mtime), is_dir);
            if (is_dir and watcher.recursive and entry.kind != .sym_link) {
                try self.watchTree(watcher, child, false, emit_created);
            }
        }
    }

    fn addWatch(self: *Backend, watcher: *Watcher, path: []const u8, root: bool) !bool {
        const path_z = try self.allocator.dupeSentinel(u8, path, 0);
        defer self.allocator.free(path_z);
        try self.references.ensureUnusedCapacity(1);
        try self.bindings.ensureUnusedCapacity(self.allocator, 1);
        const owned = try self.allocator.dupe(u8, path);
        var transferred = false;
        defer if (!transferred) self.allocator.free(owned);

        const rc = linux.inotify_add_watch(self.fd, path_z, WATCH_MASK);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOSPC => return error.NoSpaceLeft,
            .MFILE, .NFILE => return error.EMFILE,
            else => if (root) return error.WatchFailed else return false,
        }
        const wd: i32 = @intCast(rc);
        for (self.bindings.items, 0..) |binding, index| {
            if (binding.watcher != watcher or !std.mem.eql(u8, binding.path, path)) continue;
            if (binding.wd == wd) return true;
            self.releaseBinding(self.bindings.swapRemove(index));
            break;
        }
        const entry = self.references.getOrPutAssumeCapacity(wd);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
        self.bindings.appendAssumeCapacity(.{ .wd = wd, .watcher = watcher, .path = owned });
        transferred = true;
        return true;
    }

    fn releaseBinding(self: *Backend, binding: Binding) void {
        self.allocator.free(binding.path);
        const count = self.references.getPtr(binding.wd).?;
        count.* -= 1;
        if (count.* == 0) {
            _ = self.references.remove(binding.wd);
            _ = linux.inotify_rm_watch(self.fd, binding.wd);
        }
    }

    pub fn poll(self: *Backend, now_ms: i64) !bool {
        var touched = false;
        const Match = struct { watcher: *Watcher, path: []u8 };
        var matches: std.ArrayList(Match) = .empty;
        defer matches.deinit(self.allocator);

        while (true) {
            const bytes = posix.read(self.fd, &self.buffer) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return err,
            };
            if (bytes == 0) break;

            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= bytes) {
                const event: *const linux.inotify_event = @ptrCast(@alignCast(&self.buffer[offset]));
                offset += @sizeOf(linux.inotify_event) + event.len;

                if ((event.mask & IN_Q_OVERFLOW) != 0) {
                    for (self.bindings.items) |binding| {
                        try binding.watcher.recordError("Event queue overflowed");
                        binding.watcher.markDirty(now_ms);
                        touched = true;
                    }
                    continue;
                }
                if ((event.mask & IN_IGNORED) != 0) {
                    var i = self.bindings.items.len;
                    while (i > 0) {
                        i -= 1;
                        if (self.bindings.items[i].wd == event.wd) self.allocator.free(self.bindings.swapRemove(i).path);
                    }
                    _ = self.references.remove(event.wd);
                    continue;
                }

                const name = if (event.len > 0) event.getName() else null;
                defer {
                    for (matches.items) |match| self.allocator.free(match.path);
                    matches.clearRetainingCapacity();
                }
                for (self.bindings.items) |binding| {
                    if (binding.wd != event.wd) continue;

                    const path = if (name) |value|
                        try std.fs.path.join(self.allocator, &.{ binding.path, value })
                    else
                        try self.allocator.dupe(u8, binding.path);
                    errdefer self.allocator.free(path);
                    try matches.append(self.allocator, .{ .watcher = binding.watcher, .path = path });
                }
                for (matches.items) |match| {
                    if (match.watcher.isIgnored(match.path)) continue;
                    try self.handleEvent(match.watcher, match.path, event.mask);
                    match.watcher.markDirty(now_ms);
                    touched = true;
                }
            }
        }

        return touched;
    }

    fn handleEvent(
        self: *Backend,
        watcher: *Watcher,
        path: []const u8,
        mask: u32,
    ) !void {
        const is_self = (mask & (IN_DELETE_SELF | IN_MOVE_SELF)) != 0;

        if ((mask & (IN_CREATE | IN_MOVED_TO)) != 0) {
            const stat = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch return;
            const is_dir = stat.kind == .directory;
            if (is_dir and watcher.ignore.isDirectoryIgnored(path)) return;
            try watcher.recordCreate(path, mtimeNs(stat.mtime), is_dir);
            if (is_dir and watcher.recursive) {
                self.watchTree(watcher, path, false, true) catch |err| switch (err) {
                    error.NoSpaceLeft => try watcher.recordError("No space left on device"),
                    error.EMFILE => try watcher.recordError("EMFILE"),
                    else => return err,
                };
            }
            return;
        }

        if ((mask & (IN_MODIFY | IN_ATTRIB)) != 0) {
            const stat = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch return;
            try watcher.recordUpdate(path, mtimeNs(stat.mtime));
            return;
        }

        if ((mask & (IN_DELETE | IN_DELETE_SELF | IN_MOVED_FROM | IN_MOVE_SELF)) != 0) {
            try watcher.recordDelete(path);
            self.removeBindingsUnder(watcher, path);
            if (is_self and std.mem.eql(u8, path, watcher.dir)) {
                try watcher.recordError("Watcher shutdown because watched path got deleted");
            }
        }
    }

    fn removeBindingsUnder(self: *Backend, watcher: *Watcher, path: []const u8) void {
        var index: usize = 0;
        while (index < self.bindings.items.len) {
            const item = self.bindings.items[index];
            if (item.watcher == watcher and @import("dirTree.zig").DirTree.isSubtree(item.path, path)) {
                const binding = self.bindings.orderedRemove(index);
                self.releaseBinding(binding);
                continue;
            }
            index += 1;
        }
    }
};

fn mtimeNs(timestamp: Io.Timestamp) i64 {
    return @intCast(timestamp.toNanoseconds());
}

test "inotify shares kernel watches, prunes exclusions, and watches moved-in children" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/node_modules/pkg");
    try tmp.dir.createDirPath(io, "outside/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/nested/child", .data = "a" });
    const root = try tmp.dir.realPathFileAlloc(io, "root", a);
    defer a.free(root);
    const child = try std.fs.path.join(a, &.{ root, "incoming", "nested", "child" });
    defer a.free(child);
    var backend = try Backend.init(a, io);
    defer backend.deinit();
    const one = try Watcher.init(a, io, root, &.{"**/node_modules/**"}, true);
    defer one.deinit();
    const two = try Watcher.init(a, io, root, &.{"**/node_modules/**"}, true);
    defer two.deinit();
    try backend.subscribe(one);
    try backend.subscribe(two);
    try std.testing.expectEqual(@as(u32, 1), backend.references.count());
    try std.testing.expectEqual(@as(usize, 2), backend.bindings.items.len);
    try tmp.dir.rename("outside", tmp.dir, "root/incoming", io);
    _ = try backend.poll(100);
    try std.testing.expect(one.tree.find(child) != null and two.tree.find(child) != null);
    const events = try one.events.getEvents(a);
    defer a.free(events);
    for (events) |e| {
        if (e.type == .create and std.mem.eql(u8, e.path, child)) break;
    } else return error.MissingChildCreate;
    backend.unsubscribe(one);
    try tmp.dir.rename("root/incoming", tmp.dir, "outside", io);
    _ = try backend.poll(200);
    try std.testing.expect(!two.failed and two.tree.find(child) == null);
    backend.unsubscribe(two);
    try std.testing.expectEqual(@as(u32, 0), backend.references.count());
    const info_path = try std.fmt.allocPrint(a, "/proc/self/fdinfo/{d}", .{backend.fd});
    defer a.free(info_path);
    const info = try Io.Dir.cwd().readFileAlloc(io, info_path, a, .limited(65536));
    defer a.free(info);
    try std.testing.expect(std.mem.indexOf(u8, info, "inotify wd:") == null);
}

test "inotify skips an unreadable descendant and keeps watching its sibling" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "unreadable/nested");
    try tmp.dir.createDirPath(io, "sibling");
    var denied = try tmp.dir.openDir(io, "unreadable", .{ .iterate = true });
    defer denied.close(io);
    try denied.setPermissions(io, .fromMode(0));
    defer denied.setPermissions(io, .fromMode(0o700)) catch {};
    // Privileged test runners may traverse directories irrespective of mode.
    if (tmp.dir.openDir(io, "unreadable", .{ .iterate = true })) |opened| {
        var accessible = opened;
        accessible.close(io);
        return error.SkipZigTest;
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var backend = try Backend.init(a, io);
    defer backend.deinit();
    const watcher = try Watcher.init(a, io, root, &.{}, true);
    defer watcher.deinit();
    try backend.subscribe(watcher);
    defer backend.unsubscribe(watcher);
    try tmp.dir.writeFile(io, .{ .sub_path = "sibling/change", .data = "" });
    _ = try backend.poll(100);
    const path = try tmp.dir.realPathFileAlloc(io, "sibling/change", a);
    defer a.free(path);
    try std.testing.expect(!watcher.failed and watcher.tree.find(path) != null);
}
