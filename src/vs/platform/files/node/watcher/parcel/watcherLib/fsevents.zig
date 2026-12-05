// Port of `src/macos/FSEventsBackend.cc` from `@parcel/watcher` v2.5.6
// (external package), the backend VS Code's file watcher uses on macOS.
//
// CoreServices delivers stream callbacks on a serial dispatch queue. After
// invalidation a synchronous queue barrier drains outstanding callbacks
// before their context can be released. A pipe signals the worker on delivery.
//
// Snapshot APIs stay generic `DirTree` snapshots in `root.zig`; this backend
// only serves the live recursive watch.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const watcher_mod = @import("watcher.zig");
const Watcher = watcher_mod.Watcher;
const root_mod = @import("root.zig");
const WaitHandle = root_mod.WaitHandle;

comptime {
    if (builtin.os.tag != .macos) @compileError("FSEvents backend is only for macOS");
}

// ---------------------------------------------------------------------------
// CoreFoundation / CoreServices bindings
// ---------------------------------------------------------------------------

const CFIndex = isize;
const CFStringRef = ?*const anyopaque;
const CFArrayRef = ?*const anyopaque;
const CFMutableArrayRef = ?*anyopaque;
const CFAllocatorRef = ?*const anyopaque;
const FSEventStreamRef = ?*anyopaque;
const FSEventStreamEventId = u64;
const FSEventStreamCreateFlags = u32;
const FSEventStreamCallback = *const fn (
    stream_ref: ?*anyopaque,
    client_callback_info: ?*anyopaque,
    num_events: usize,
    event_paths: ?*anyopaque,
    event_flags: [*c]const u32,
    event_ids: [*c]const u64,
) callconv(.c) void;

const FSEventStreamContext = extern struct {
    version: CFIndex,
    info: ?*anyopaque,
    retain: ?*const anyopaque,
    release: ?*const anyopaque,
    copy_description: ?*const anyopaque,
};

const CFArrayCallBacks = extern struct {
    version: CFIndex,
    retain: ?*const anyopaque,
    release: ?*const anyopaque,
    copy_description: ?*const anyopaque,
    equal: ?*const anyopaque,
};

extern "c" fn CFStringCreateWithCString(allocator: CFAllocatorRef, c_str: [*:0]const u8, encoding: u32) ?*const anyopaque;
extern "c" fn CFArrayCreate(allocator: CFAllocatorRef, values: [*c]const ?*const anyopaque, num_values: CFIndex, callbacks: ?*const anyopaque) ?*const anyopaque;
extern "c" fn CFArrayCreateMutable(allocator: CFAllocatorRef, capacity: CFIndex, callbacks: ?*const anyopaque) ?*anyopaque;
extern "c" fn CFArrayAppendValue(array: CFMutableArrayRef, value: ?*const anyopaque) void;
extern "c" fn CFRelease(value: ?*const anyopaque) void;
extern "c" fn dispatch_queue_create(label: [*:0]const u8, attr: ?*anyopaque) ?*anyopaque;
extern "c" fn dispatch_sync_f(queue: *anyopaque, context: ?*anyopaque, function: *const fn (?*anyopaque) callconv(.c) void) void;
extern "c" fn dispatch_release(queue: *anyopaque) void;
extern "c" fn FSEventStreamSetDispatchQueue(stream: FSEventStreamRef, queue: *anyopaque) void;
extern "c" fn FSEventStreamCreate(
    allocator: CFAllocatorRef,
    callback: FSEventStreamCallback,
    context: *const FSEventStreamContext,
    paths_to_watch: CFArrayRef,
    since_when: FSEventStreamEventId,
    latency: f64,
    flags: FSEventStreamCreateFlags,
) FSEventStreamRef;
extern "c" fn FSEventStreamSetExclusionPaths(stream: FSEventStreamRef, exclusion_paths: CFArrayRef) u8;
extern "c" fn FSEventStreamStart(stream: FSEventStreamRef) u8;
extern "c" fn FSEventStreamStop(stream: FSEventStreamRef) void;
extern "c" fn FSEventStreamInvalidate(stream: FSEventStreamRef) void;
extern "c" fn FSEventStreamRelease(stream: FSEventStreamRef) void;

extern "c" var kCFTypeArrayCallBacks: CFArrayCallBacks;

const kCFStringEncodingUTF8: u32 = 0x08000100;
const kFSEventStreamEventIdSinceNow: FSEventStreamEventId = 0xFFFFFFFFFFFFFFFF;
const kFSEventStreamCreateFlagFileEvents: FSEventStreamCreateFlags = 0x00000010;

// FSEventStreamEventFlags
const MUST_SCAN_SUBDIRS: u32 = 0x00000001;
const USER_DROPPED: u32 = 0x00000002;
const KERNEL_DROPPED: u32 = 0x00000004;
const EVENT_IDS_WRAPPED: u32 = 0x00000008;
const HISTORY_DONE: u32 = 0x00000010;
const ROOT_CHANGED: u32 = 0x00000020;
const MOUNT: u32 = 0x00000040;
const UNMOUNT: u32 = 0x00000080;
const ITEM_CREATED: u32 = 0x00000100;
const ITEM_REMOVED: u32 = 0x00000200;
const ITEM_INODE_META_MOD: u32 = 0x00000400;
const ITEM_RENAMED: u32 = 0x00000800;
const ITEM_MODIFIED: u32 = 0x00001000;
const ITEM_FINDER_INFO_MOD: u32 = 0x00002000;
const ITEM_CHANGE_OWNER: u32 = 0x00004000;
const ITEM_XATTR_MOD: u32 = 0x00008000;
const ITEM_IS_FILE: u32 = 0x00010000;
const ITEM_IS_DIR: u32 = 0x00020000;
const ITEM_IS_SYMLINK: u32 = 0x00040000;
const ITEM_OWN_EVENT: u32 = 0x00080000;
const ITEM_IS_HARDLINK: u32 = 0x00100000;
const ITEM_IS_LAST_HARDLINK: u32 = 0x00200000;
const ITEM_CLONED: u32 = 0x00400000;

const IGNORED_FLAGS = ITEM_IS_HARDLINK | ITEM_IS_LAST_HARDLINK | ITEM_IS_SYMLINK |
    ITEM_IS_DIR | ITEM_IS_FILE | ITEM_CLONED;

// ---------------------------------------------------------------------------
// Backend state
// ---------------------------------------------------------------------------

const StreamState = struct {
    watcher: *Watcher,
    stream: FSEventStreamRef,
    context: *CallbackContext,
    exclusions: ?CFMutableArrayRef = null,
    since: i64 = 0,
    root_inode: std.c.ino_t,
    root_device: std.c.dev_t,
    deleted_root: bool = false,
};

const CallbackContext = struct {
    backend: *Backend,
    watcher: *Watcher,
};

const RawEvent = struct {
    watcher: *Watcher,
    path: [:0]u8,
    flags: u32,
};

pub const Backend = struct {
    allocator: Allocator,
    io: Io,

    queue: *anyopaque,
    wake_pipe: [2]std.posix.fd_t,
    streams: std.AutoHashMap(*Watcher, *StreamState),
    events_mutex: Io.Mutex = .init,
    pending: std.ArrayList(RawEvent),

    pub fn create(allocator: Allocator, io: Io) !*Backend {
        const self = try allocator.create(Backend);
        errdefer allocator.destroy(self);
        const queue = dispatch_queue_create("minecode.file-watcher", null) orelse return error.QueueUnavailable;
        errdefer dispatch_release(queue);
        self.* = .{
            .wake_pipe = try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }),
            .queue = queue,
            .allocator = allocator,
            .io = io,
            .streams = std.AutoHashMap(*Watcher, *StreamState).init(allocator),
            .pending = .empty,
        };
        return self;
    }

    pub fn deinit(self: *Backend) void {
        while (self.streams.count() > 0) {
            var keys = self.streams.keyIterator();
            self.unsubscribe(keys.next().?.*);
        }
        self.discardAllEvents();
        self.streams.deinit();
        self.pending.deinit(std.heap.smp_allocator);
        dispatch_release(self.queue);
        for (self.wake_pipe) |fd| Io.Threaded.closeFd(fd);
    }

    pub fn waitHandle(self: *const Backend) WaitHandle {
        return .{ .fd = self.wake_pipe[0] };
    }

    pub fn subscribe(self: *Backend, watcher: *Watcher) !void {
        if (self.streams.contains(watcher)) return;
        const state = try self.startStream(watcher);
        errdefer {
            self.stopStream(state);
            self.destroyState(state);
            self.discardEventsFor(watcher);
        }
        try self.streams.put(watcher, state);
    }

    pub fn unsubscribe(self: *Backend, watcher: *Watcher) void {
        const state = self.streams.fetchRemove(watcher) orelse {
            self.discardEventsFor(watcher);
            return;
        };
        self.stopStream(state.value);
        self.destroyState(state.value);
        self.discardEventsFor(watcher);
    }

    fn startStream(self: *Backend, watcher: *Watcher) !*StreamState {
        const root_stat = try checkWatcher(watcher.dir);

        const state = try self.allocator.create(StreamState);
        errdefer self.allocator.destroy(state);
        const context = try self.allocator.create(CallbackContext);
        errdefer self.allocator.destroy(context);
        context.* = .{ .backend = self, .watcher = watcher };
        state.* = .{
            .watcher = watcher,
            .stream = null,
            .context = context,
            .root_inode = root_stat.ino,
            .root_device = root_stat.dev,
            .since = @intCast(Io.Timestamp.now(self.io, .real).toNanoseconds()),
        };

        const path_z = try std.fmt.allocPrintSentinel(self.allocator, "{s}", .{watcher.dir}, 0);
        defer self.allocator.free(path_z);
        const file_watch_path = CFStringCreateWithCString(null, path_z.ptr, kCFStringEncodingUTF8) orelse
            return error.StreamCreateFailed;
        defer CFRelease(file_watch_path);

        var values = [_]?*const anyopaque{file_watch_path};
        const paths_to_watch = CFArrayCreate(null, @ptrCast(&values), 1, null) orelse
            return error.StreamCreateFailed;
        defer CFRelease(paths_to_watch);

        var stream_context = FSEventStreamContext{
            .version = 0,
            .info = @ptrCast(context),
            .retain = null,
            .release = null,
            .copy_description = null,
        };
        const stream = FSEventStreamCreate(
            null,
            fseventsCallback,
            &stream_context,
            paths_to_watch,
            kFSEventStreamEventIdSinceNow,
            0.001,
            kFSEventStreamCreateFlagFileEvents | 0x00000004, // WatchRoot
        ) orelse return error.StreamCreateFailed;
        errdefer FSEventStreamRelease(stream);
        state.stream = stream;

        state.exclusions = setExclusionPaths(stream, watcher);

        errdefer if (state.exclusions) |exclusions| CFRelease(exclusions);
        FSEventStreamSetDispatchQueue(stream, self.queue);
        if (FSEventStreamStart(stream) == 0) {
            FSEventStreamInvalidate(stream);
            dispatch_sync_f(self.queue, null, barrier);
            return error.StreamStartFailed;
        }
        return state;
    }

    fn stopStream(self: *Backend, state: *StreamState) void {
        const stream = state.stream;
        if (stream == null) return;
        FSEventStreamStop(stream);
        FSEventStreamInvalidate(stream);
        dispatch_sync_f(self.queue, null, barrier);
        FSEventStreamRelease(stream);
        state.stream = null;
    }

    fn destroyState(self: *Backend, state: *StreamState) void {
        if (state.exclusions) |exclusions| CFRelease(exclusions);
        self.allocator.destroy(state.context);
        self.allocator.destroy(state);
    }

    /// `FSEventsBackend::subscribe`/callback deliver raw events; the port
    /// queues them and interprets them here on the watcher worker.
    pub fn poll(self: *Backend, now_ms: i64) !bool {
        var bytes: [256]u8 = undefined;
        while ((std.posix.read(self.wake_pipe[0], &bytes) catch 0) > 0) {}
        var batch: std.ArrayList(RawEvent) = .empty;
        defer batch.deinit(std.heap.smp_allocator);
        self.events_mutex.lockUncancelable(self.io);
        std.mem.swap(std.ArrayList(RawEvent), &batch, &self.pending);
        self.events_mutex.unlock(self.io);

        var changed = false;
        for (batch.items) |*raw_event| {
            defer std.heap.smp_allocator.free(raw_event.path);
            const state = self.streams.get(raw_event.watcher) orelse continue;
            if (self.applyEvent(state, raw_event.path, raw_event.flags)) {
                changed = true;
                raw_event.watcher.markDirty(now_ms);
            }
            if (state.deleted_root) {
                raw_event.watcher.recordError("Watcher shutdown because watched path got deleted") catch {};
                self.unsubscribe(raw_event.watcher);
                changed = true;
            }
        }
        return changed;
    }

    fn applyEvent(_: *Backend, state: *StreamState, path: [:0]const u8, flags: u32) bool {
        const watcher = state.watcher;
        var changed = false;

        if ((flags & MUST_SCAN_SUBDIRS) != 0) {
            if ((flags & USER_DROPPED) != 0) {
                watcher.recordError("Events were dropped by the FSEvents client. File system must be re-scanned.") catch {};
            } else if ((flags & KERNEL_DROPPED) != 0) {
                watcher.recordError("Events were dropped by the kernel. File system must be re-scanned.") catch {};
            } else {
                watcher.recordError("Too many events. File system must be re-scanned.") catch {};
            }
            changed = true;
        }
        if ((flags & (ROOT_CHANGED | UNMOUNT)) != 0) {
            const same = if (checkWatcher(watcher.dir)) |stat| stat.dev == state.root_device and stat.ino == state.root_inode else |_| false;
            if (!same) {
                watcher.recordDelete(watcher.dir) catch return changed;
                state.deleted_root = true;
                return true;
            }
            if (flags & ~(ROOT_CHANGED | UNMOUNT | IGNORED_FLAGS) == 0) return changed;
        }
        if ((flags & HISTORY_DONE) != 0) return changed;
        if ((flags & ~IGNORED_FLAGS) == 0) return changed;
        if (watcher.isIgnored(path)) return changed;

        const is_created = (flags & ITEM_CREATED) != 0;
        const is_removed = (flags & ITEM_REMOVED) != 0;
        const is_renamed = (flags & ITEM_RENAMED) != 0;
        const is_modified = (flags & ITEM_MODIFIED) != 0 or
            (flags & ITEM_INODE_META_MOD) != 0 or
            (flags & ITEM_FINDER_INFO_MOD) != 0 or
            (flags & ITEM_CHANGE_OWNER) != 0 or
            (flags & ITEM_XATTR_MOD) != 0;
        const is_dir = (flags & ITEM_IS_DIR) != 0;

        if (is_created and !(is_removed or is_modified or is_renamed)) {
            watcher.tree.add(path, 0, is_dir) catch return changed;
            watcher.events.create(path) catch return changed;
            return true;
        }
        if (is_removed and !(is_created or is_modified or is_renamed)) {
            watcher.tree.remove(path);
            watcher.events.remove(path) catch {};
            if (std.mem.eql(u8, path, watcher.dir)) state.deleted_root = true;
            return true;
        }
        if (is_modified and !(is_created or is_removed or is_renamed)) {
            var file: std.c.Stat = undefined;
            if (statPath(path, &file) != 0) return changed;
            const mtime = mtimeNs(file.mtimespec);
            if (watcher.tree.find(path)) |entry| {
                if (mtime == entry.mtime_ns and file.mtimespec.nsec != 0) return changed;
                entry.mtime_ns = mtime;
            } else {
                watcher.tree.add(path, mtime, isDirFromMode(file.mode)) catch return changed;
            }
            watcher.events.update(path) catch {};
            return true;
        }

        // Ambiguous flags: stat and canonical existence disambiguate.
        var file: std.c.Stat = undefined;
        if (statPath(path, &file) != 0 or !pathExists(path)) {
            watcher.tree.remove(path);
            watcher.events.remove(path) catch {};
            if (std.mem.eql(u8, path, watcher.dir)) state.deleted_root = true;
            return true;
        }

        const birth = mtimeNs(file.birthtimespec);
        const mtime = mtimeNs(file.mtimespec);
        const entry = watcher.tree.find(path);
        if (entry != null and entry.?.mtime_ns == mtime and file.mtimespec.nsec != 0) return changed;

        if (is_modified and (entry != null or (birth <= state.since and birth != 0))) {
            if (entry) |value| value.mtime_ns = mtime else watcher.tree.add(path, mtime, isDirFromMode(file.mode)) catch return changed;
            watcher.events.update(path) catch {};
        } else {
            watcher.tree.add(path, mtime, isDirFromMode(file.mode)) catch return changed;
            watcher.events.create(path) catch {};
        }
        return true;
    }

    fn discardEventsFor(self: *Backend, watcher: *Watcher) void {
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        var index: usize = 0;
        while (index < self.pending.items.len) {
            if (self.pending.items[index].watcher != watcher) {
                index += 1;
                continue;
            }
            const event = self.pending.orderedRemove(index);
            std.heap.smp_allocator.free(event.path);
        }
    }

    fn discardAllEvents(self: *Backend) void {
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        for (self.pending.items) |event| std.heap.smp_allocator.free(event.path);
        self.pending.clearRetainingCapacity();
    }

    fn pushEvent(self: *Backend, watcher: *Watcher, path_z: [:0]const u8, flags: u32) void {
        const copy = std.heap.smp_allocator.dupeSentinel(u8, path_z, 0) catch return;
        self.events_mutex.lockUncancelable(self.io);
        defer self.events_mutex.unlock(self.io);
        self.pending.append(std.heap.smp_allocator, .{
            .watcher = watcher,
            .path = copy,
            .flags = flags,
        }) catch {
            std.heap.smp_allocator.free(copy);
            return;
        };
        while (std.posix.errno(std.c.write(self.wake_pipe[1], "E", 1)) == .INTR) {}
    }
};

fn barrier(_: ?*anyopaque) callconv(.c) void {}

fn fseventsCallback(
    _: ?*anyopaque,
    info: ?*anyopaque,
    num_events: usize,
    event_paths: ?*anyopaque,
    event_flags: [*c]const u32,
    _: [*c]const u64,
) callconv(.c) void {
    if (info == null or event_paths == null or event_flags == null) return;
    const context: *CallbackContext = @ptrCast(@alignCast(info.?));
    const paths: [*c]const [*c]const u8 = @ptrCast(@alignCast(event_paths.?));
    var index: usize = 0;
    while (index < num_events) : (index += 1) {
        const path_ptr = paths[index];
        if (path_ptr == null) continue;
        const path = std.mem.span(path_ptr);
        context.backend.pushEvent(context.watcher, path, event_flags[index]);
    }
}

fn checkWatcher(dir: []const u8) !std.c.Stat {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{dir}, 0) catch return error.NameTooLong;
    var file: std.c.Stat = undefined;
    if (std.c.stat(path.ptr, &file) != 0) return error.WatchFailed;
    if (!isDirFromMode(file.mode)) return error.NotDir;
    return file;
}

fn setExclusionPaths(stream: FSEventStreamRef, watcher: *const Watcher) ?CFMutableArrayRef {
    const paths = watcher.ignore.paths[0..@min(8, watcher.ignore.paths.len)];
    if (paths.len == 0) return null;
    const exclusions = CFArrayCreateMutable(null, @intCast(paths.len), &kCFTypeArrayCallBacks) orelse return null;
    for (paths) |excluded| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&buffer, "{s}", .{excluded}, 0) catch continue;
        const string = CFStringCreateWithCString(null, path_z.ptr, kCFStringEncodingUTF8) orelse continue;
        CFArrayAppendValue(exclusions, string);
        CFRelease(string);
    }
    _ = FSEventStreamSetExclusionPaths(stream, exclusions);
    return exclusions;
}

fn statPath(path: [:0]const u8, file: *std.c.Stat) c_int {
    return std.c.fstatat(std.c.AT.FDCWD, path.ptr, file, std.c.AT.SYMLINK_NOFOLLOW);
}

/// Upstream `pathExists` disambiguates case-only renames by comparing the
/// canonical path (`F_GETPATH`) with the event path.
fn pathExists(path: [:0]const u8) bool {
    const fd = std.c.open(path.ptr, .{
        .ACCMODE = .RDONLY,
        .SYMLINK = true,
        .CLOEXEC = true,
    });
    if (fd < 0) return false;
    const fd_t: std.posix.fd_t = @intCast(fd);
    defer std.Io.Threaded.closeFd(fd_t);

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.c.fcntl(fd, std.c.F.GETPATH, &buffer) == -1) return false;
    const canonical = std.mem.sliceTo(&buffer, 0);
    return std.mem.eql(u8, path, canonical);
}

fn mtimeNs(ts: std.c.timespec) i64 {
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

fn isDirFromMode(mode: std.c.mode_t) bool {
    return (mode & std.c.S.IFMT) == std.c.S.IFDIR;
}

test "FSEvents Backend: rapid create and stop drains dispatch callbacks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for (0..32) |_| {
        const backend = try Backend.create(allocator, io);
        backend.deinit();
        allocator.destroy(backend);
    }
}

test "FSEvents classifies preexisting files and drains writes during unsubscribe" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "existing", .data = "before" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const file = try tmp.dir.realPathFileAlloc(io, "existing", a);
    defer a.free(file);
    const self = try Backend.create(a, io);
    defer {
        self.deinit();
        a.destroy(self);
    }
    for (0..12) |_| {
        const watcher = try Watcher.init(a, io, root, &.{}, true);
        defer watcher.deinit();
        try self.subscribe(watcher);
        defer self.unsubscribe(watcher);
        try tmp.dir.writeFile(io, .{ .sub_path = "existing", .data = "after" });
        try std.testing.expect(self.applyEvent(self.streams.get(watcher).?, file, ITEM_CREATED | ITEM_MODIFIED));
        const events = try watcher.events.getEvents(a);
        defer a.free(events);
        try std.testing.expectEqual(@import("event.zig").EventType.update, events[0].type);
    }
}

test "FSEvents distinguishes dangling symlinks and replaced roots" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmp.dir.realPathFileAlloc(io, "root", a);
    defer a.free(root);
    const self = try Backend.create(a, io);
    defer {
        self.deinit();
        a.destroy(self);
    }
    const watcher = try Watcher.init(a, io, root, &.{}, true);
    defer watcher.deinit();
    try self.subscribe(watcher);
    defer self.unsubscribe(watcher);
    try tmp.dir.symLink(io, "missing", "root/dangling", .{});
    const path = try std.fmt.allocPrintSentinel(a, "{s}/dangling", .{root}, 0);
    defer a.free(path);
    const state = self.streams.get(watcher).?;
    try std.testing.expect(self.applyEvent(state, path, ITEM_CREATED | ITEM_RENAMED | ITEM_IS_SYMLINK));
    const events = try watcher.events.getEvents(a);
    defer a.free(events);
    try std.testing.expectEqual(@import("event.zig").EventType.create, events[0].type);
    try tmp.dir.rename("root", tmp.dir, "moved", io);
    try tmp.dir.createDirPath(io, "root");
    try std.testing.expect(self.applyEvent(state, root, ROOT_CHANGED));
    try std.testing.expect(state.deleted_root);
}
