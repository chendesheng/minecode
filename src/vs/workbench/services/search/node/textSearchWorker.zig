// Zig adaptation of the workspace text-search worker. It walks each root,
// matches editor snapshots and disk files with PCRE2, and transfers owned
// per-file matches through the bounded workbench result queue.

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
    pattern: engine.Pattern,
    snapshots: []const Snapshot,

    io_state: std.Io.Threaded,
    io: Io,
    worker: *TextSearch,
    finished: std.atomic.Value(bool) = .init(false),
    progress: ?search.SearchProgressListener = null,

    /// Main-thread-owned messages routed out of `.message` events.
    messages: std.ArrayListUnmanaged(search.SearchMessage) = .empty,
    /// Files displaced while routing messages / waiting for work.
    pending_files: std.ArrayListUnmanaged(Item) = .empty,
    stash: ?WorkerEvent = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    pub fn init(allocator: Allocator, query: *const search.TextQuery, pattern: engine.Pattern, snapshots: []const Snapshot) !*TextSearchWorker {
        const self = try allocator.create(TextSearchWorker);
        errdefer allocator.destroy(self);
        self.* = undefined;
        self.allocator = allocator;
        self.query = query;
        self.pattern = pattern;
        self.snapshots = snapshots;
        self.io_state = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = processEnviron() });
        errdefer self.io_state.deinit();
        self.io = self.io_state.io();
        self.finished = .init(false);
        self.progress = null;
        self.messages = .empty;
        self.pending_files = .empty;
        self.stash = null;
        self.cancelled = .init(false);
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
        for (self.pending_files.items) |*item| item.deinit();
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

    /// Transfers up to `max_files` queued files to the caller. Returns an
    /// empty slice while the worker is still running.
    pub fn takeBatch(self: *TextSearchWorker, allocator: Allocator, max_files: usize) ![]Item {
        var result = std.array_list.Managed(Item).init(allocator);
        errdefer result.deinit();
        if (max_files == 0) return result.toOwnedSlice();

        if (self.stash) |event| {
            self.stash = null;
            self.routeEvent(event, &result, max_files);
        }
        while (self.pending_files.items.len > 0 and result.items.len < max_files) {
            const item = self.pending_files.orderedRemove(0);
            try result.append(item);
        }
        while (result.items.len < max_files) {
            const maybe_event = self.worker.tryReceive(self.io) catch break;
            const event = maybe_event orelse break;
            self.routeEvent(event, &result, max_files);
            if (self.stash != null) break;
        }
        return result.toOwnedSlice();
    }

    fn routeEvent(self: *TextSearchWorker, event: WorkerEvent, result: *std.array_list.Managed(Item), max_files: usize) void {
        const owned = event;
        switch (owned) {
            .file => |transfer| {
                var mutable = transfer;
                const item = mutable.take();
                if (result.items.len < max_files) {
                    result.append(item) catch {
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
        if (self.stash != null or self.pending_files.items.len > 0) return true;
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
        self.pattern.prepare(&self.cancelled);
        for (self.snapshots) |snapshot| {
            if (self.cancelled.load(.acquire)) return;
            if (try self.pattern.searchFile(self.allocator, self.query, snapshot.path, snapshot.content, &self.cancelled)) |file| {
                try self.queueFile(file, 0, false, true, port, serial);
            }
        }
        for (self.query.folder_queries, 0..) |folder_query, folder_index| {
            if (self.cancelled.load(.acquire)) return;
            try self.runFolder(folder_query, folder_index, port, serial);
        }
    }

    fn runFolder(self: *TextSearchWorker, folder_query: search.FolderQuery, folder_index: usize, port: *TextSearch.ParentPort, serial: Io) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const temp = arena.allocator();
        const options = glob.Options{ .ignore_case = self.query.ignore_glob_case or folder_query.ignore_glob_case };
        const exceptions = try collectExceptionGlobs(temp, self.query);
        const includes = try ripgrep.splitGlobList(temp, folder_query.include_pattern orelse self.query.include_pattern);
        const follow = !(folder_query.ignore_symlinks orelse !self.query.settings.follow_symlinks);
        var visitor = NativeVisitor{
            .follow = follow,
            .worker = self,
            .port = port,
            .io = serial,
            .folder_index = folder_index,
            .includes = try glob.Expression.init(temp, includes, options),
            .excludes = try glob.Expression.init(temp, try collectExcludeGlobs(temp, self.query, folder_query), options),
            .exceptions = try glob.Expression.init(temp, exceptions, options),
        };
        const callback = ripgrep.disk_walk.Visitor{ .context = &visitor, .visit = NativeVisitor.visit };
        try ripgrep.walkFolder(self.allocator, serial, folder_query, self.query.settings, false, follow, callback);
        if (visitor.failure) |err| return err;
        if (exceptions.len > 0 and !self.cancelled.load(.acquire)) {
            visitor.exception_run = true;
            try ripgrep.walkFolder(self.allocator, serial, folder_query, self.query.settings, true, follow, callback);
            if (visitor.failure) |err| return err;
        }
    }

    const NativeVisitor = struct {
        worker: *TextSearchWorker,
        port: *TextSearch.ParentPort,
        io: Io,
        folder_index: usize,
        exception_run: bool = false,
        follow: bool,
        failure: ?anyerror = null,
        includes: glob.Expression,
        excludes: glob.Expression,
        exceptions: glob.Expression,

        fn visit(context: ?*anyopaque, entry: *const ripgrep.disk_walk.Entry) ripgrep.disk_walk.VisitAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.worker.cancelled.load(.acquire)) return .stop;
            const relative = entry.relativePath();
            if (!self.exception_run and self.excludes.matches(relative)) return .skip_dir;
            if (!ripgrep.isSearchableFile(self.io, entry, self.follow)) return .cont;
            if (self.exception_run) {
                var path = relative;
                while (!self.exceptions.matches(path)) path = std.fs.path.dirname(path) orelse return .cont;
            }
            if (!self.includes.isEmpty() and !self.includes.matches(relative)) return .cont;
            self.searchEntry(entry) catch |err| {
                self.failure = err;
                return .stop;
            };
            return .cont;
        }

        fn searchEntry(self: *@This(), entry: *const ripgrep.disk_walk.Entry) !void {
            const worker = self.worker;
            const limit: Io.Limit = if (worker.query.max_file_size) |size| .limited(size) else .unlimited;
            const bytes = Io.Dir.cwd().readFileAlloc(self.io, entry.path, worker.allocator, limit) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return,
            };
            defer worker.allocator.free(bytes);
            if (try worker.pattern.searchFile(worker.allocator, worker.query, entry.relativePath(), bytes, &worker.cancelled)) |file| {
                try worker.queueFile(file, self.folder_index, self.exception_run, false, self.port, self.io);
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
        serial: Io,
    ) !void {
        var item = Item{
            .open_buffer = open_buffer,
            .folder_index = folder_index,
            .exception_run = exception_run,
            .file = file,
        };
        port.postMessageBlocking(serial, .{ .file = ui.Transfer(Item).init(item) }) catch |err| {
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
