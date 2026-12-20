// Zig adaptation of the workspace text-search worker. It walks each root
// in parallel with zlob, matches editor snapshots and disk files with SIMD +
// PCRE2 JIT, and transfers owned per-file matches through the bounded
// workbench result queue.

const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const search = @import("../common/search.zig");
const glob = @import("../../../../base/common/glob.zig");
const ripgrep = @import("./ripgrepFileSearch.zig");
const engine = @import("./ripgrepTextSearchEngine.zig");

const queue_limit = 256;
// APFS VFS namecache/vnode locks saturate around 4 concurrent workers on macOS,
// whereas Linux dcache scales further.
const max_search_workers: u16 = if (builtin.os.tag == .macos) 4 else 12;
const max_retained_read_buf: usize = 2 * 1024 * 1024;
const vcs_folders = [_][]const u8{ ".git", ".svn", ".hg", ".jj" };

pub const Snapshot = struct { path: []u8, content: []u8 };

pub const Item = struct {
    open_buffer: bool = false,
    folder_index: usize,
    exception_run: bool = false,
    file: engine.ParsedFile,

    pub fn deinit(self: *Item) void {
        self.file.deinit();
    }
};

pub const WorkerEvent = union(enum) {
    file: ui.Transfer(Item),
    message: search.SearchMessage,

    pub fn deinit(self: *WorkerEvent, allocator: Allocator) void {
        switch (self.*) {
            .file => |*transfer| transfer.deinitSelf(),
            .message => |message| allocator.free(message.text),
        }
        self.* = undefined;
    }
};

const TextSearch = ui.Worker(void, WorkerEvent, .{ .capacity = queue_limit });

pub const TextSearchWorker = struct {
    allocator: Allocator,
    query: *const search.TextQuery,
    pattern: *engine.Pattern,
    snapshots: []const Snapshot,
    open_paths: *const std.StringHashMap(void),
    has_sibling_clauses: bool,

    io_state: std.Io.Threaded,
    io: Io,
    worker: *TextSearch,
    finished: std.atomic.Value(bool) = .init(false),
    progress: ?search.SearchProgressListener = null,

    /// Main-thread-owned messages routed out of `.message` events.
    messages: std.ArrayList(search.SearchMessage) = .empty,
    /// Files displaced while routing messages / waiting for work.
    pending_files: std.ArrayList(Item) = .empty,
    pending_head: usize = 0,
    stash: ?WorkerEvent = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    matched_total: std.atomic.Value(usize) = .init(0),

    pub fn init(
        allocator: Allocator,
        query: *const search.TextQuery,
        pattern: *engine.Pattern,
        snapshots: []const Snapshot,
        open_paths: *const std.StringHashMap(void),
        has_sibling_clauses: bool,
    ) !*TextSearchWorker {
        const self = try allocator.create(TextSearchWorker);
        errdefer allocator.destroy(self);
        self.* = undefined;
        self.allocator = allocator;
        self.query = query;
        self.pattern = pattern;
        self.snapshots = snapshots;
        self.open_paths = open_paths;
        self.has_sibling_clauses = has_sibling_clauses;
        self.io_state = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = processEnviron() });
        errdefer self.io_state.deinit();
        self.io = self.io_state.io();
        self.finished = .init(false);
        self.progress = null;
        self.messages = .empty;
        self.pending_files = .empty;
        self.pending_head = 0;
        self.stash = null;
        self.cancelled = .init(false);
        self.matched_total = .init(0);
        self.worker = TextSearch.start(WorkerHooks, allocator, self.io, self) catch {
            return error.ThreadSpawnFailed;
        };
        errdefer self.worker.terminate(self.io);
        return self;
    }

    pub fn deinit(self: *TextSearchWorker) void {
        self.cancel();
        self.worker.terminate(self.io);
        if (self.stash) |*event| event.deinit(self.allocator);
        self.stash = null;
        for (self.pending_files.items[self.pending_head..]) |*item| item.deinit();
        self.pending_files.deinit(self.allocator);
        for (self.messages.items) |message| self.allocator.free(message.text);
        self.messages.deinit(self.allocator);
        self.io_state.deinit();
        self.allocator.destroy(self);
    }

    fn workerWake(self: *TextSearchWorker) ui.WorkerIo.Wake {
        return .{ .context = self, .notify = onWorkerWake };
    }

    fn onWorkerWake(context: *anyopaque) void {
        const self: *TextSearchWorker = @ptrCast(@alignCast(context));
        if (self.progress) |listener| listener.notify(listener.context);
    }

    pub fn cancel(self: *TextSearchWorker) void {
        self.cancelled.store(true, .release);
        // Closing the worker->main direction immediately wakes a worker
        // blocked in `postMessageBlocking` with `error.Closed`.
        var port = self.worker.port();
        port.closeIncoming(self.io);
    }

    /// Transfers up to `max_files` queued files to the caller.
    pub fn takeBatch(self: *TextSearchWorker, allocator: Allocator, max_files: usize) ![]Item {
        var result: std.ArrayList(Item) = .empty;
        errdefer result.deinit(allocator);
        if (max_files == 0) return result.toOwnedSlice(allocator);

        if (self.stash) |event| {
            self.stash = null;
            self.routeEvent(allocator, event, &result, max_files);
        }
        while (self.pending_head < self.pending_files.items.len and result.items.len < max_files) {
            const item = self.pending_files.items[self.pending_head];
            self.pending_head += 1;
            try result.append(allocator, item);
        }
        if (self.pending_head == self.pending_files.items.len) {
            self.pending_files.clearRetainingCapacity();
            self.pending_head = 0;
        }
        while (result.items.len < max_files) {
            const maybe_event = self.worker.tryReceive(self.io) catch break;
            const event = maybe_event orelse break;
            self.routeEvent(allocator, event, &result, max_files);
            if (self.stash != null) break;
        }
        return result.toOwnedSlice(allocator);
    }

    fn routeEvent(self: *TextSearchWorker, allocator: Allocator, event: WorkerEvent, result: *std.ArrayList(Item), max_files: usize) void {
        const owned = event;
        switch (owned) {
            .file => |transfer| {
                var mutable = transfer;
                const item = mutable.take();
                if (result.items.len < max_files) {
                    result.append(allocator, item) catch {
                        self.stash = .{ .file = ui.Transfer(Item).init(item) };
                    };
                } else {
                    self.stash = .{ .file = ui.Transfer(Item).init(item) };
                }
            },
            .message => |message| {
                self.messages.append(self.allocator, message) catch self.allocator.free(message.text);
            },
        }
    }

    pub fn setProgressListener(self: *TextSearchWorker, listener: search.SearchProgressListener) void {
        self.progress = listener;
        self.worker.setWake(self.io, self.workerWake());
        if (self.finished.load(.acquire) or self.hasQueued()) listener.notify(listener.context);
    }

    pub fn isFinished(self: *TextSearchWorker) bool {
        return self.finished.load(.acquire) or self.worker.isClosed();
    }

    pub fn hasQueued(self: *TextSearchWorker) bool {
        if (self.stash != null or self.pending_head < self.pending_files.items.len) return true;
        return self.worker.hasPending();
    }

    /// Waits up to `timeout_ms` for work or completion.
    pub fn waitForWork(self: *TextSearchWorker, timeout_ms: i64) bool {
        if (self.hasQueued() or self.isFinished()) return true;
        if (timeout_ms <= 0) return false;
        const maybe_event = self.worker.receiveTimeout(self.io, .fromMilliseconds(timeout_ms)) catch |err| switch (err) {
            error.Timeout => null,
            error.Closed => return true,
            error.Canceled => return false,
        };
        if (maybe_event) |event| {
            self.stash = event;
            return true;
        }
        return false;
    }

    /// Takes runtime messages accumulated by the worker.
    pub fn takeMessages(self: *TextSearchWorker, allocator: Allocator) ![]search.SearchMessage {
        _ = allocator;
        if (self.stash) |event| {
            self.stash = null;
            switch (event) {
                .message => |message| self.messages.append(self.allocator, message) catch self.allocator.free(message.text),
                .file => |transfer| {
                    var mutable = transfer;
                    var item = mutable.take();
                    self.pending_files.append(self.allocator, item) catch |err| {
                        item.deinit();
                        return err;
                    };
                },
            }
        }
        while (true) {
            const maybe_event = self.worker.tryReceive(self.io) catch break;
            const event = maybe_event orelse break;
            switch (event) {
                .message => |message| self.messages.append(self.allocator, message) catch self.allocator.free(message.text),
                .file => |transfer| {
                    var mutable = transfer;
                    var item = mutable.take();
                    self.pending_files.append(self.allocator, item) catch |err| {
                        item.deinit();
                        return err;
                    };
                },
            }
        }
        return self.messages.toOwnedSlice(self.allocator);
    }

    fn runWorker(self: *TextSearchWorker, port: *TextSearch.ParentPort, serial: Io) void {
        self.work(port, serial) catch |err| {
            if (!self.cancelled.load(.acquire)) {
                self.addMessageFmt("Text search failed: {s}", .{@errorName(err)}, port, serial);
            }
        };
        self.finished.store(true, .release);
    }

    fn work(self: *TextSearchWorker, port: *TextSearch.ParentPort, serial: Io) !void {
        self.pattern.prepare();
        const limit = self.query.max_results +| 1;

        if (self.snapshots.len > 0) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var spans: std.ArrayList(engine.Span) = .empty;
            defer spans.deinit(self.allocator);
            var match_state: ?engine.MatchState = null;
            defer if (match_state) |*ms| ms.deinit();

            for (self.snapshots) |snapshot| {
                if (self.cancelled.load(.acquire)) return;
                if (!self.has_sibling_clauses and self.matched_total.load(.monotonic) >= limit) return;
                _ = arena.reset(.retain_capacity);
                const file_limit = if (self.has_sibling_clauses) limit else limit -| self.matched_total.load(.monotonic);
                if (try self.pattern.searchFileWithState(
                    self.allocator,
                    arena.allocator(),
                    &spans,
                    &match_state,
                    self.query,
                    snapshot.path,
                    snapshot.content,
                    file_limit,
                    &self.cancelled,
                )) |file| {
                    if (!self.has_sibling_clauses) {
                        _ = self.matched_total.fetchAdd(countRanges(file.matches), .monotonic);
                    }
                    try self.queueFile(file, 0, false, true, port, serial);
                }
            }
        }

        for (self.query.folder_queries, 0..) |folder_query, folder_index| {
            if (self.cancelled.load(.acquire)) return;
            if (!self.has_sibling_clauses and self.matched_total.load(.monotonic) >= limit) return;
            try self.runFolder(folder_query, folder_index, port, limit);
        }
    }

    fn runFolder(self: *TextSearchWorker, folder_query: search.FolderQuery, folder_index: usize, port: *TextSearch.ParentPort, limit: usize) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const temp = arena.allocator();
        const options = glob.Options{ .ignore_case = self.query.ignore_glob_case or folder_query.ignore_glob_case };
        const exclude_dir_options = glob.Options{ .ignore_case = options.ignore_case, .trim_for_exclusions = true };
        const exceptions = try collectExceptionGlobs(temp, self.query);
        const exclude_globs = try collectExcludeGlobs(temp, self.query, folder_query);
        const include_expr = folder_query.include_pattern orelse self.query.include_pattern;
        var includes = try glob.GlobList.initWithOptions(self.allocator, include_expr, options);
        defer includes.deinit();

        const exceptions_expr = try glob.Expression.init(temp, exceptions, options);
        const follow = !(folder_query.ignore_symlinks orelse !self.query.settings.follow_symlinks);
        const cpu_count: u16 = @intCast(@max(std.Thread.getCpuCount() catch 1, 1));
        const n_workers: u16 = @min(cpu_count, max_search_workers);

        const slots = try self.allocator.alloc(WorkerSlot, n_workers);
        for (slots) |*slot| slot.* = WorkerSlot.init(self.allocator);
        defer {
            for (slots) |*slot| slot.deinit(self.allocator);
            self.allocator.free(slots);
        }

        const folder_fd: ?std.posix.fd_t = if (comptime builtin.os.tag != .windows and builtin.link_libc) blk: {
            var dir_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
            const folder_z = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{folder_query.folder}, 0) catch break :blk null;
            const raw_fd = std.c.open(folder_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
            break :blk if (raw_fd >= 0) @intCast(raw_fd) else null;
        } else null;
        defer if (comptime builtin.os.tag != .windows and builtin.link_libc) {
            if (folder_fd) |dfd| std.Io.Threaded.closeFd(dfd);
        };

        var visitor = NativeVisitor{
            .follow = follow,
            .worker = self,
            .port = port,
            .folder_index = folder_index,
            .folder_path = std.mem.trimEnd(u8, folder_query.folder, "/\\"),
            .folder_fd = folder_fd,
            .limit = limit,
            .has_sibling_clauses = self.has_sibling_clauses,
            .has_open_paths = self.open_paths.count() > 0,
            .includes = &includes,
            .excludes_dir = try glob.Expression.init(temp, exclude_globs, exclude_dir_options),
            .excludes_file = try glob.Expression.init(temp, exclude_globs, options),
            .exceptions = exceptions_expr,
            .skipped_vcs_mask = skippedVcsMask(exceptions_expr),
            .slots = slots,
        };
        const callback = ripgrep.disk_walk.Visitor{ .context = &visitor, .visit = NativeVisitor.visit };
        try ripgrep.walkFolderWithThreads(self.allocator, self.io, folder_query, self.query.settings, false, follow, n_workers, callback);
        for (slots) |*slot| {
            if (slot.failure) |err| return err;
        }
        if (exceptions.len > 0 and !self.cancelled.load(.acquire)) {
            if (!self.has_sibling_clauses and self.matched_total.load(.monotonic) >= limit) return;
            visitor.exception_run = true;
            try ripgrep.walkFolderWithThreads(self.allocator, self.io, folder_query, self.query.settings, true, follow, n_workers, callback);
            for (slots) |*slot| {
                if (slot.failure) |err| return err;
            }
        }
    }

    const WorkerSlot = struct {
        // Keep each worker's hot scratch state on its own cache line.
        match_state: ?engine.MatchState align(std.atomic.cache_line) = null,
        read_buf: std.ArrayList(u8) = .empty,
        scratch_arena: std.heap.ArenaAllocator,
        spans: std.ArrayList(engine.Span) = .empty,
        failure: ?anyerror = null,

        fn init(allocator: Allocator) WorkerSlot {
            return .{
                .scratch_arena = std.heap.ArenaAllocator.init(allocator),
            };
        }

        fn deinit(self: *WorkerSlot, allocator: Allocator) void {
            if (self.match_state) |*ms| ms.deinit();
            self.read_buf.deinit(allocator);
            self.scratch_arena.deinit();
            self.spans.deinit(allocator);
        }
    };

    const NativeVisitor = struct {
        worker: *TextSearchWorker,
        port: *TextSearch.ParentPort,
        folder_index: usize,
        folder_path: []const u8,
        folder_fd: ?std.posix.fd_t,
        limit: usize,
        has_sibling_clauses: bool,
        has_open_paths: bool,
        exception_run: bool = false,
        follow: bool,
        includes: *const glob.GlobList,
        excludes_dir: glob.Expression,
        excludes_file: glob.Expression,
        exceptions: glob.Expression,
        skipped_vcs_mask: u8,
        slots: []WorkerSlot,

        fn visit(context: ?*anyopaque, entry: *const ripgrep.disk_walk.Entry) ripgrep.disk_walk.VisitAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.worker.cancelled.load(.acquire)) return .stop;
            if (!self.has_sibling_clauses and self.worker.matched_total.load(.monotonic) >= self.limit) return .stop;

            const relative = entry.relativePath();
            if (entry.kind == .directory) {
                if (!self.exception_run) {
                    if (self.excludes_dir.matches(relative)) return .skip_dir;
                    if (!self.includes.isEmpty() and !self.includes.couldMatchBeneath(relative)) return .skip_dir;
                } else {
                    if (isSkippedVcsDir(entry.basename(), self.skipped_vcs_mask)) return .skip_dir;
                    if (!isPathOrParentMatched(self.exceptions, relative) and !self.exceptions.couldMatchBeneath(relative)) return .skip_dir;
                }
                return .cont;
            }

            if (entry.kind != .file and !(self.follow and entry.kind == .sym_link)) return .cont;

            if (!self.exception_run) {
                if (self.excludes_file.matches(relative)) return .cont;
            } else {
                if (isInSkippedVcsPath(relative, self.skipped_vcs_mask)) return .cont;
                if (!isPathOrParentMatched(self.exceptions, relative)) return .cont;
            }

            if (!self.includes.isEmpty() and (!self.includes.hasPositiveRule() or !self.includes.matches(relative))) return .cont;
            if (self.has_open_paths and self.isOpenBuffer(relative)) return .cont;

            const slot = &self.slots[entry.worker_id];
            self.searchEntry(entry, slot) catch |err| {
                slot.failure = err;
                return .stop;
            };
            return .cont;
        }

        fn isOpenBuffer(self: *const @This(), relative: []const u8) bool {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const sep_len: usize = 1;
            const total = self.folder_path.len + sep_len + relative.len;
            if (total > buf.len) return false;
            @memcpy(buf[0..self.folder_path.len], self.folder_path);
            buf[self.folder_path.len] = '/';
            @memcpy(buf[self.folder_path.len + 1 .. total], relative);
            if (builtin.os.tag == .windows) {
                for (buf[0..total]) |*ch| {
                    if (ch.* == '\\') ch.* = '/';
                }
            }
            return self.worker.open_paths.contains(buf[0..total]);
        }

        fn searchEntry(self: *@This(), entry: *const ripgrep.disk_walk.Entry, slot: *WorkerSlot) !void {
            const worker = self.worker;
            const bytes = (try readEntryBytes(worker.io, worker.allocator, self.folder_fd, entry, &slot.read_buf, worker.query.max_file_size)) orelse return;
            defer if (slot.read_buf.capacity > max_retained_read_buf) {
                slot.read_buf.clearAndFree(worker.allocator);
            };
            _ = slot.scratch_arena.reset(.retain_capacity);

            const file_limit = if (self.has_sibling_clauses)
                self.limit
            else blk: {
                const already = worker.matched_total.load(.monotonic);
                if (already >= self.limit) return;
                break :blk self.limit - already;
            };

            if (try worker.pattern.searchFileWithState(
                worker.allocator,
                slot.scratch_arena.allocator(),
                &slot.spans,
                &slot.match_state,
                worker.query,
                entry.relativePath(),
                bytes,
                file_limit,
                &worker.cancelled,
            )) |file| {
                if (!self.has_sibling_clauses) {
                    _ = worker.matched_total.fetchAdd(countRanges(file.matches), .monotonic);
                }
                // Always post through worker.io (thread-safe std.Io.Threaded), never a single-fiber WorkerIo.
                try worker.queueFile(file, self.folder_index, self.exception_run, false, self.port, worker.io);
            }
        }
    };

    fn queueFile(
        self: *TextSearchWorker,
        file: engine.ParsedFile,
        folder_index: usize,
        exception_run: bool,
        open_buffer: bool,
        port: *TextSearch.ParentPort,
        io: Io,
    ) !void {
        var item = Item{
            .open_buffer = open_buffer,
            .folder_index = folder_index,
            .exception_run = exception_run,
            .file = file,
        };
        port.postMessageBlocking(io, .{ .file = ui.Transfer(Item).init(item) }) catch |err| {
            item.deinit();
            if (err == error.Closed and self.cancelled.load(.acquire)) return;
            return err;
        };
    }

    fn addMessageFmt(self: *TextSearchWorker, comptime fmt: []const u8, args: anytype, port: *TextSearch.ParentPort, serial: Io) void {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        self.sendOwnedMessage(text, .warning, port, serial);
    }

    fn sendOwnedMessage(self: *TextSearchWorker, text: []u8, kind: search.SearchMessageKind, port: *TextSearch.ParentPort, serial: Io) void {
        _ = self;
        _ = port.postMessageOrDrop(serial, .{ .message = .{ .text = text, .kind = kind } });
    }
};

fn readEntryBytes(
    io: Io,
    allocator: Allocator,
    folder_fd: ?std.posix.fd_t,
    entry: *const ripgrep.disk_walk.Entry,
    read_buf: *std.ArrayList(u8),
    max_file_size: ?usize,
) !?[]const u8 {
    if (comptime builtin.os.tag != .windows and builtin.link_libc) {
        const fd_t: std.posix.fd_t = blk: {
            const rel = entry.relativePath();
            if (folder_fd) |dfd| {
                if (rel.len > 0) {
                    break :blk std.posix.openatZ(dfd, @ptrCast(rel.ptr), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
                }
            }
            const raw_fd = std.c.open(@ptrCast(entry.path.ptr), .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (raw_fd < 0) return null;
            break :blk @intCast(raw_fd);
        };
        const file: Io.File = .{ .handle = fd_t, .flags = .{ .nonblocking = false } };
        defer file.close(io);

        const stat = file.stat(io) catch return null;
        if (stat.kind != .file or stat.size == 0) return null;
        const file_size = std.math.cast(usize, stat.size) orelse return null;
        if (max_file_size) |limit| {
            if (file_size > limit) return null;
        }
        try read_buf.resize(allocator, file_size);
        var total: usize = 0;
        while (total < file_size) {
            const n = std.c.read(fd_t, read_buf.items.ptr + total, file_size - total);
            if (n < 0) {
                if (std.c.errno(n) == .INTR) continue;
                return null;
            }
            if (n == 0) break;
            total += @intCast(n);
        }
        return read_buf.items[0..total];
    }

    const limit: Io.Limit = if (max_file_size) |size| .limited(size) else .unlimited;
    const bytes = Io.Dir.cwd().readFileAlloc(io, entry.path, allocator, limit) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    read_buf.clearAndFree(allocator);
    read_buf.items = bytes;
    read_buf.capacity = bytes.len;
    return read_buf.items;
}

fn countRanges(matches: []const search.TextSearchMatch) usize {
    var count: usize = 0;
    for (matches) |match| count += match.range_locations.len;
    return count;
}

fn skippedVcsMask(exceptions: glob.Expression) u8 {
    var mask: u8 = 0;
    for (vcs_folders, 0..) |folder, idx| {
        var named = false;
        for (exceptions.patterns) |pattern| {
            for (pattern.segments) |segment| {
                if (std.mem.eql(u8, segment, folder)) {
                    named = true;
                    break;
                }
            }
            if (named) break;
        }
        if (!named) mask |= @as(u8, 1) << @intCast(idx);
    }
    return mask;
}

fn isSkippedVcsDir(name: []const u8, mask: u8) bool {
    for (vcs_folders, 0..) |folder, idx| {
        if ((mask & (@as(u8, 1) << @intCast(idx))) != 0 and std.mem.eql(u8, name, folder)) return true;
    }
    return false;
}

fn isInSkippedVcsPath(path: []const u8, mask: u8) bool {
    if (mask == 0) return false;
    var index: usize = 0;
    while (index < path.len) {
        while (index < path.len and (path[index] == '/' or path[index] == '\\')) index += 1;
        if (index >= path.len) break;
        var end = index;
        while (end < path.len and path[end] != '/' and path[end] != '\\') end += 1;
        if (isSkippedVcsDir(path[index..end], mask)) return true;
        index = end;
    }
    return false;
}

fn isPathOrParentMatched(expr: glob.Expression, relative: []const u8) bool {
    var path = relative;
    while (true) {
        if (expr.matches(path)) return true;
        path = parentPath(path) orelse return false;
    }
}

fn parentPath(path: []const u8) ?[]const u8 {
    var end = path.len;
    while (end > 0) : (end -= 1) {
        if (path[end - 1] == '/' or path[end - 1] == '\\') {
            if (end == 1) return null;
            return path[0 .. end - 1];
        }
    }
    return null;
}

const WorkerHooks = struct {
    pub const State = struct {
        client: *TextSearchWorker,
        io: Io,
        port: TextSearch.ParentPort,
    };

    pub fn setup(state: *State, client: *TextSearchWorker, io: Io, port: TextSearch.ParentPort) void {
        state.* = .{ .client = client, .io = io, .port = port };
    }

    pub fn run(state: *State) void {
        var port = state.port;
        state.client.runWorker(&port, state.io);
    }
};

fn processEnviron() std.process.Environ {
    return switch (builtin.os.tag) {
        .windows => .{ .block = .global },
        else => if (builtin.link_libc)
            .{ .block = .{ .slice = @ptrCast(@as([:null]?[*:0]u8, std.mem.span(std.c.environ))) } }
        else
            .empty,
    };
}

fn collectExceptionGlobs(allocator: Allocator, query: *const search.TextQuery) ![][]u8 {
    const config_exceptions = try glob.getExcludeExceptions(allocator, query.exclude_entries);
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |value| allocator.free(value);
        result.deinit(allocator);
    }
    for (config_exceptions) |value| {
        try result.append(allocator, try allocator.dupe(u8, value));
    }
    freeStrings(allocator, config_exceptions);

    const pieces = try ripgrep.splitGlobList(allocator, query.exclude_pattern);
    defer {
        for (pieces) |value| allocator.free(value);
        allocator.free(pieces);
    }
    for (pieces) |value| {
        if (!std.mem.startsWith(u8, value, "!") or value.len == 1) continue;
        try result.append(allocator, try allocator.dupe(u8, value[1..]));
    }
    return result.toOwnedSlice(allocator);
}

fn collectExcludeGlobs(
    allocator: Allocator,
    query: *const search.TextQuery,
    folder_query: search.FolderQuery,
) ![][]u8 {
    var globs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (globs.items) |value| allocator.free(value);
        globs.deinit(allocator);
    }
    for (query.exclude_entries) |entry| {
        if (!entry.enabled or entry.when != null) continue;
        if (glob.isExcludeException(entry.pattern)) continue;
        try globs.append(allocator, try allocator.dupe(u8, entry.pattern));
    }
    const user_excludes = try ripgrep.splitGlobList(allocator, query.exclude_pattern);
    defer {
        for (user_excludes) |value| allocator.free(value);
        allocator.free(user_excludes);
    }
    for (user_excludes) |value| {
        if (value.len == 0 or std.mem.startsWith(u8, value, "!")) continue;
        try globs.append(allocator, try allocator.dupe(u8, value));
    }
    for (query.folder_queries) |other| {
        if (std.mem.eql(u8, other.folder, folder_query.folder)) continue;
        if (!isEqualOrParent(other.folder, folder_query.folder)) continue;
        const relative = std.mem.trimStart(u8, other.folder[folder_query.folder.len..], "/\\");
        if (relative.len == 0) continue;
        const copy = try allocator.dupe(u8, relative);
        errdefer allocator.free(copy);
        for (copy) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        try globs.append(allocator, copy);
    }
    return globs.toOwnedSlice(allocator);
}

fn isEqualOrParent(path: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, path, parent)) return true;
    if (path.len <= parent.len) return false;
    if (!std.mem.startsWith(u8, path, parent)) return false;
    return path[parent.len] == '/' or path[parent.len] == '\\';
}

fn freeStrings(allocator: Allocator, values: []const []const u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}

const time_compat = @import("../../../../base/common/timeCompat.zig");
