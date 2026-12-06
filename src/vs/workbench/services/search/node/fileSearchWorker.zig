// Terminal adaptation of the quick-open file-search cache in
// `src/vs/workbench/contrib/search/browser/anythingQuickAccess.ts` and
// `src/vs/workbench/contrib/search/common/cacheState.ts`.
//
// Upstream quick open calls `ISearchService.fileSearch`; the search process
// runs `rg --files` once and the browser filters the cached listing for each
// keystroke. The terminal has no separate search process, so this worker owns
// one `ui.Worker` thread: `beginSession` runs one native directory walk per
// picker session, and `request` filters and scores the cached raw paths with
// the shared fuzzy scorer. Commands and results cross the non-blocking message
// channel; only the walker pointer and generation counters are shared.
//
// Latest request wins: requests carry a generation, scoring checks it between
// cache entries, and only the newest result is published. Session changes bump
// a second generation so a listing is discarded when the picker hides, the
// workspace changes, or a new session starts. All strings in a published
// result are owned by the worker until `takeResult` transfers them.

const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const glob = @import("../../../../base/common/glob.zig");
const filters = @import("../../../../base/common/filters.zig");
const fuzzy_scorer = @import("../../../../base/common/fuzzyScorer.zig");
const search = @import("../common/search.zig");
const file_search = @import("./fileSearch.zig");
const FileWalker = file_search.FileWalker;
const WalkOutcome = file_search.WalkOutcome;
const time_compat = @import("../../../../base/common/timeCompat.zig");

pub const MAX_RESULTS: usize = 512;
pub const DEFAULT_MAX_CACHED_FILES: usize = 200_000;
pub const MISSING_RIPGREP_MESSAGE = "Go to File requires ripgrep (`rg`) on PATH";

pub const Options = struct {
    on_change: ?search.SearchProgressListener = null,
    /// Executable resolved from `PATH`. Tests inject a fake command here.
    rg_path: []const u8 = "rg",
    threads: ?usize = null,
    max_cached_files: usize = DEFAULT_MAX_CACHED_FILES,
};

pub const Result = struct {
    allocator: Allocator,
    filter: []u8,
    matches: []search.FileMatch,
    /// Present when the listing failed. The provider reports it once and then
    /// clears the busy state.
    error_message: ?[]u8,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.filter);
        for (self.matches) |*match| match.deinit();
        self.allocator.free(self.matches);
        if (self.error_message) |message| self.allocator.free(message);
    }
};

const Folder = struct {
    resource: []u8,
    name: []u8,
};

const Session = struct {
    allocator: Allocator,
    folders: []Folder,
    excludes: []glob.ExcludeEntry,
    settings: search.FileSearchSettings,

    fn init(
        allocator: Allocator,
        folders: []const search.FolderInfo,
        excludes: []const glob.ExcludeEntry,
        settings: search.FileSearchSettings,
    ) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const owned_folders = try allocator.alloc(Folder, folders.len);
        errdefer allocator.free(owned_folders);
        var copied_folders: usize = 0;
        errdefer for (owned_folders[0..copied_folders]) |folder| {
            allocator.free(folder.resource);
            allocator.free(folder.name);
        };
        for (folders, 0..) |folder, index| {
            const resource = try allocator.dupe(u8, folder.resource);
            errdefer allocator.free(resource);
            const name = try allocator.dupe(u8, folder.name);
            errdefer allocator.free(name);
            owned_folders[index] = .{ .resource = resource, .name = name };
            copied_folders += 1;
        }

        const owned_excludes = try allocator.alloc(glob.ExcludeEntry, excludes.len);
        errdefer allocator.free(owned_excludes);
        var copied_excludes: usize = 0;
        errdefer for (owned_excludes[0..copied_excludes]) |entry| {
            allocator.free(entry.pattern);
            if (entry.when) |when| allocator.free(when);
        };
        for (excludes, 0..) |entry, index| {
            const pattern = try allocator.dupe(u8, entry.pattern);
            errdefer allocator.free(pattern);
            const when = if (entry.when) |value| try allocator.dupe(u8, value) else null;
            owned_excludes[index] = .{ .pattern = pattern, .enabled = entry.enabled, .when = when };
            copied_excludes += 1;
        }

        self.* = .{
            .allocator = allocator,
            .folders = owned_folders,
            .excludes = owned_excludes,
            .settings = settings,
        };
        return self;
    }

    pub fn deinit(self: *Session) void {
        for (self.folders) |folder| {
            self.allocator.free(folder.resource);
            self.allocator.free(folder.name);
        }
        self.allocator.free(self.folders);
        for (self.excludes) |entry| {
            self.allocator.free(entry.pattern);
            if (entry.when) |when| self.allocator.free(when);
        }
        self.allocator.free(self.excludes);
        self.allocator.destroy(self);
    }
};

const CacheEntry = struct {
    raw: search.RawFileMatch,
    path: []u8,
    description: []u8,

    fn deinit(self: *CacheEntry, allocator: Allocator) void {
        self.raw.deinit(allocator);
        allocator.free(self.path);
        allocator.free(self.description);
    }
};

const Listing = struct {
    allocator: Allocator,
    /// Arena that owns every string in `cache` and `error_message`. It is
    /// transferred to the worker on success and destroyed with the session.
    cache_allocator: Allocator,
    arena: ?*std.heap.ArenaAllocator = null,
    cache: []CacheEntry,
    error_message: ?[]u8,

    fn deinit(self: *Listing) void {
        for (self.cache) |*entry| entry.deinit(self.cache_allocator);
        self.cache_allocator.free(self.cache);
        if (self.error_message) |message| self.cache_allocator.free(message);
        if (self.arena) |arena| {
            arena.deinit();
            self.allocator.destroy(arena);
        }
    }
};

const Command = union(enum) {
    begin_session: struct {
        epoch: u64,
        session: ui.Transfer(*Session),
    },
    filter: struct {
        session_epoch: u64,
        request_epoch: u64,
        filter: ui.SharedBytes,
    },
    end_session: struct {
        epoch: u64,
        done: *Io.Event,
    },

    pub fn deinit(self: *Command, allocator: Allocator) void {
        _ = allocator;
        switch (self.*) {
            .begin_session => |*value| {
                // `Transfer(*Session).deinitSelf()` cannot see through the
                // pointer type; free the session explicitly when the command
                // is dropped before the worker consumes it.
                if (value.session.value) |session| {
                    session.deinit();
                    value.session.value = null;
                }
            },
            .filter => |*value| value.filter.release(),
            .end_session => {},
        }
        self.* = undefined;
    }
};

const SearchEvent = union(enum) {
    listing_ready: u64,
    result: struct {
        session_epoch: u64,
        request_epoch: u64,
        result: ui.Transfer(*Result),
    },

    pub fn deinit(self: *SearchEvent, allocator: Allocator) void {
        switch (self.*) {
            .listing_ready => {},
            .result => |*value| {
                // The transfer holds a pointer to a heap Result; free both the
                // result contents and its allocation when the event is
                // discarded unread.
                if (value.result.value) |result| {
                    result.deinit();
                    allocator.destroy(result);
                    value.result.value = null;
                }
            },
        }
        self.* = undefined;
    }
};

const SearchWorker = ui.Worker(Command, SearchEvent, .{ .capacity = 64 });

pub const FileSearchWorker = struct {
    allocator: Allocator,
    /// Child processes and pipe reads use a dedicated threaded Io. Callers may
    /// pass the global single-threaded Io (the workbench does), which is not
    /// safe for concurrent spawns from the worker thread.
    io_state: std.Io.Threaded,
    io: Io,
    rg_path: []u8,
    threads: ?usize,
    max_cached_files: usize,
    on_change: ?search.SearchProgressListener,

    worker: *SearchWorker,
    session_epoch: std.atomic.Value(u64) = .init(0),
    request_epoch: std.atomic.Value(u64) = .init(0),

    /// Guards only the walker pointer so `beginSession`/`endSession` can kill a
    /// running `rg` child immediately. All cache/session state lives on the
    /// worker thread.
    walker_mutex: Io.Mutex = .init,
    active_walker: ?*FileWalker = null,

    listing: std.atomic.Value(bool) = .init(false),
    computing: std.atomic.Value(bool) = .init(false),
    /// Main-thread-owned newest non-stale result.
    latest_result: ?*Result = null,

    pub fn init(allocator: Allocator, options: Options) !*FileSearchWorker {
        const self = try allocator.create(FileSearchWorker);
        errdefer allocator.destroy(self);
        self.* = undefined;
        self.allocator = allocator;
        self.rg_path = try allocator.dupe(u8, options.rg_path);
        errdefer allocator.free(self.rg_path);
        self.threads = options.threads;
        self.max_cached_files = options.max_cached_files;
        self.on_change = options.on_change;
        self.io_state = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = processEnviron() });
        errdefer self.io_state.deinit();
        self.io = self.io_state.io();
        self.session_epoch = .init(0);
        self.request_epoch = .init(0);
        self.walker_mutex = .init;
        self.active_walker = null;
        self.listing = .init(false);
        self.computing = .init(false);
        self.latest_result = null;
        self.worker = SearchWorker.start(WorkerHooks, allocator, self.io, self) catch {
            return error.ThreadSpawnFailed;
        };
        errdefer self.worker.terminate(self.io);
        const wake = self.workerWake();
        self.worker.setWake(self.io, wake);
        return self;
    }

    pub fn deinit(self: *FileSearchWorker) void {
        self.endSession();
        self.worker.terminate(self.io);
        self.clearLatestResult();
        self.io_state.deinit();
        self.allocator.free(self.rg_path);
        self.allocator.destroy(self);
    }

    fn workerWake(self: *FileSearchWorker) ui.WorkerIo.Wake {
        return .{ .context = self, .notify = onWorkerWake };
    }

    fn onWorkerWake(context: *anyopaque) void {
        const self: *FileSearchWorker = @ptrCast(@alignCast(context));
        if (self.on_change) |listener| listener.notify(listener.context);
    }

    fn cancelActiveWalker(self: *FileSearchWorker) void {
        self.walker_mutex.lockUncancelable(self.io);
        defer self.walker_mutex.unlock(self.io);
        if (self.active_walker) |walker| walker.cancel();
    }

    fn clearLatestResult(self: *FileSearchWorker) void {
        if (self.latest_result) |result| {
            result.deinit();
            self.allocator.destroy(result);
            self.latest_result = null;
        }
    }

    fn replaceLatestResult(self: *FileSearchWorker, result: *Result) void {
        self.clearLatestResult();
        self.latest_result = result;
    }

    fn handleEvent(self: *FileSearchWorker, event: SearchEvent) void {
        var owned = event;
        switch (owned) {
            .listing_ready => |epoch| {
                if (epoch == self.session_epoch.load(.acquire)) self.listing.store(false, .release);
            },
            .result => |*value| {
                var transfer = value.result;
                const result = transfer.take();
                if (value.session_epoch != self.session_epoch.load(.acquire) or
                    value.request_epoch != self.request_epoch.load(.acquire))
                {
                    result.deinit();
                    self.allocator.destroy(result);
                    return;
                }
                self.replaceLatestResult(result);
                self.computing.store(false, .release);
            },
        }
    }

    fn drainEvents(self: *FileSearchWorker) void {
        while (true) {
            const maybe_event = self.worker.tryReceive(self.io) catch return;
            const event = maybe_event orelse return;
            self.handleEvent(event);
        }
    }

    /// Starts a new listing session. The worker owns copies of `folders` and
    /// `excludes`; the caller may free its slices when this returns.
    pub fn beginSession(
        self: *FileSearchWorker,
        folders: []const search.FolderInfo,
        excludes: []const glob.ExcludeEntry,
        settings: search.FileSearchSettings,
    ) !void {
        const session = try Session.init(self.allocator, folders, excludes, settings);
        var transfer = ui.Transfer(*Session).init(session);
        errdefer transfer.deinitSelf();

        const epoch = self.session_epoch.fetchAdd(1, .release) + 1;
        _ = self.request_epoch.fetchAdd(1, .release);
        self.clearLatestResult();
        self.listing.store(true, .release);
        self.computing.store(false, .release);
        // Interrupt a listing that belongs to the previous session. The walker
        // is only cleared by the worker under the same mutex.
        self.cancelActiveWalker();
        self.worker.postMessage(self.io, .{ .begin_session = .{
            .epoch = epoch,
            .session = transfer.move(),
        } }) catch |err| {
            self.listing.store(false, .release);
            return err;
        };
    }

    /// Queues the newest quick-open filter. Replaces any still-pending filter.
    pub fn request(self: *FileSearchWorker, filter: []const u8) !void {
        const copy = try ui.SharedBytes.dupe(self.allocator, filter);
        var owned = copy;
        errdefer owned.release();
        const session_epoch = self.session_epoch.fetchAdd(0, .acquire);
        const request_epoch = self.request_epoch.fetchAdd(1, .release) + 1;
        self.clearLatestResult();
        self.computing.store(true, .release);
        self.worker.postMessage(self.io, .{ .filter = .{
            .session_epoch = session_epoch,
            .request_epoch = request_epoch,
            .filter = owned,
        } }) catch |err| {
            self.computing.store(false, .release);
            return err;
        };
    }

    pub fn hasResult(self: *FileSearchWorker, filter: []const u8) bool {
        self.drainEvents();
        const result = self.latest_result orelse return false;
        return std.mem.eql(u8, result.filter, filter);
    }

    pub fn hasAnyResult(self: *FileSearchWorker) bool {
        self.drainEvents();
        return self.latest_result != null;
    }

    /// Waits up to `timeout_ms` for a published result without consuming it.
    pub fn waitForResult(self: *FileSearchWorker, timeout_ms: i64) bool {
        self.drainEvents();
        if (self.latest_result != null) return true;
        if (timeout_ms <= 0) return false;
        const deadline = time_compat.milliTimestamp(self.io) + timeout_ms;
        while (self.latest_result == null) {
            const now = time_compat.milliTimestamp(self.io);
            if (now >= deadline) break;
            const remaining = @max(deadline - now, 1);
            const maybe_event = self.worker.receiveTimeout(self.io, .fromMilliseconds(remaining)) catch |err| switch (err) {
                error.Timeout => null,
                error.Closed, error.Canceled => break,
            };
            if (maybe_event) |event| self.handleEvent(event);
        }
        return self.latest_result != null;
    }

    /// Transfers the published result to the caller.
    pub fn takeResult(self: *FileSearchWorker, timeout_ms: i64) ?Result {
        _ = self.waitForResult(timeout_ms);
        self.drainEvents();
        const result = self.latest_result orelse return null;
        self.latest_result = null;
        const value = result.*;
        self.allocator.destroy(result);
        return value;
    }

    /// Transfers the result only when it belongs to `filter`.
    pub fn takeResultFor(self: *FileSearchWorker, filter: []const u8, timeout_ms: i64) ?Result {
        _ = self.waitForResult(timeout_ms);
        self.drainEvents();
        const result = self.latest_result orelse return null;
        if (!std.mem.eql(u8, result.filter, filter)) return null;
        self.latest_result = null;
        const value = result.*;
        self.allocator.destroy(result);
        return value;
    }

    pub fn isBusy(self: *FileSearchWorker) bool {
        self.drainEvents();
        if (self.listing.load(.acquire) or self.computing.load(.acquire)) return true;
        return self.worker.outgoingPendingCount() > 0;
    }

    /// Cancels the active listing and discards the session cache/result. The
    /// caller blocks only until the child has been killed and the worker has
    /// cleared its state, so the workspace snapshot can be released safely.
    pub fn endSession(self: *FileSearchWorker) void {
        const epoch = self.session_epoch.fetchAdd(1, .release) + 1;
        _ = self.request_epoch.fetchAdd(1, .release);
        self.clearLatestResult();
        self.listing.store(false, .release);
        self.computing.store(false, .release);
        self.cancelActiveWalker();

        var done: Io.Event = .unset;
        self.worker.postMessage(self.io, .{ .end_session = .{
            .epoch = epoch,
            .done = &done,
        } }) catch return;
        done.waitUncancelable(self.io);
        self.drainEvents();
    }
};

const WorkerState = struct {
    client: *FileSearchWorker,
    io: Io,
    port: SearchWorker.ParentPort,
    active_session: ?*Session = null,
    active_session_epoch: u64 = 0,
    cache: []CacheEntry = &.{},
    cache_allocator: Allocator,
    cache_arena: ?*std.heap.ArenaAllocator = null,
    cache_ready: bool = false,
    cache_error: ?[]u8 = null,
    error_announced: bool = false,

    fn clearState(self: *WorkerState) void {
        if (self.active_session) |session| {
            session.deinit();
            self.active_session = null;
        }
        for (self.cache) |*entry| entry.deinit(self.cache_allocator);
        if (self.cache.len > 0) self.cache_allocator.free(self.cache);
        self.cache = &.{};
        if (self.cache_error) |message| self.cache_allocator.free(message);
        self.cache_error = null;
        self.cache_allocator = self.client.allocator;
        if (self.cache_arena) |arena| {
            arena.deinit();
            self.client.allocator.destroy(arena);
            self.cache_arena = null;
        }
        self.cache_ready = false;
        self.error_announced = false;
        self.active_session_epoch = 0;
        self.cancelWalker();
    }

    fn cancelWalker(self: *WorkerState) void {
        const client = self.client;
        client.walker_mutex.lockUncancelable(client.io);
        defer client.walker_mutex.unlock(client.io);
        if (client.active_walker) |walker| walker.cancel();
    }

    fn setWalker(self: *WorkerState, walker: ?*FileWalker) void {
        const client = self.client;
        client.walker_mutex.lockUncancelable(client.io);
        defer client.walker_mutex.unlock(client.io);
        client.active_walker = walker;
    }

    fn processCommand(self: *WorkerState, command: *Command) void {
        var owned = command;
        defer owned.deinit(self.client.allocator);
        switch (owned.*) {
            .begin_session => |*value| self.beginSession(value),
            .filter => |*value| self.applyFilter(value),
            .end_session => |value| {
                self.clearState();
                value.done.set(self.client.io);
            },
        }
    }

    fn beginSession(self: *WorkerState, command: *@FieldType(Command, "begin_session")) void {
        if (command.epoch != self.client.session_epoch.load(.acquire)) return;
        const session = command.session.take();
        self.clearState();
        self.active_session = session;
        self.active_session_epoch = command.epoch;

        var listing = self.buildListing(session, command.epoch);
        if (self.client.session_epoch.load(.acquire) != command.epoch) {
            listing.deinit();
            if (self.active_session_epoch == command.epoch) self.clearState();
            return;
        }
        self.cache = listing.cache;
        self.cache_allocator = listing.cache_allocator;
        self.cache_arena = listing.arena;
        self.cache_error = listing.error_message;
        self.cache_ready = true;
        listing.cache = &.{};
        listing.error_message = null;
        listing.arena = null;

        _ = self.port.postMessageOrDrop(self.io, .{ .listing_ready = command.epoch });
    }

    fn applyFilter(self: *WorkerState, command: *@FieldType(Command, "filter")) void {
        if (command.session_epoch != self.client.session_epoch.load(.acquire)) return;
        if (command.request_epoch != self.client.request_epoch.load(.acquire)) return;
        if (self.active_session == null or !self.cache_ready) return;

        const result = self.computeResult(command.filter.slice(), command.session_epoch, command.request_epoch) orelse return;
        _ = self.port.postMessageOrDrop(self.io, .{ .result = .{
            .session_epoch = command.session_epoch,
            .request_epoch = command.request_epoch,
            .result = ui.Transfer(*Result).init(result),
        } });
    }

    fn emptyListing(self: *WorkerState, message: ?[]u8) Listing {
        return .{
            .allocator = self.client.allocator,
            .cache_allocator = self.client.allocator,
            .cache = &.{},
            .error_message = message,
        };
    }

    fn buildListing(self: *WorkerState, session: *Session, session_epoch: u64) Listing {
        const client = self.client;
        if (session.folders.len == 0) return self.emptyListing(null);

        var folder_infos = std.array_list.Managed(search.FolderInfo).init(client.allocator);
        defer folder_infos.deinit();
        for (session.folders) |folder| {
            folder_infos.append(.{ .resource = folder.resource, .name = folder.name }) catch {
                return self.emptyListing(null);
            };
        }

        // The listing is the hot path: a large checkout has one allocation per
        // path field. A per-session arena turns those into a handful of chunk
        // allocations, which matters in debug builds where the general-purpose
        // allocator records stack traces for every allocation.
        const arena = client.allocator.create(std.heap.ArenaAllocator) catch return self.emptyListing(null);
        arena.* = std.heap.ArenaAllocator.init(client.allocator);
        // The walker borrows this arena. On cancellation/error, release
        // its allocations before releasing the arena itself; on success
        // the listing takes ownership of the arena.
        var adopted = false;
        defer if (!adopted) {
            arena.deinit();
            client.allocator.destroy(arena);
        };
        const arena_allocator = arena.allocator();

        // Multi-root listings prefix result search paths with the folder name,
        // mirroring `QueryBuilder.commonQuery`.
        var query = search.FileQuery.init(client.allocator, folder_infos.items, .{
            .max_results = client.max_cached_files,
            .settings = session.settings,
        }) catch {
            return self.emptyListing(null);
        };
        defer query.deinit();

        var walker = FileWalker.init(arena_allocator, client.io, &query, client.rg_path) catch |err| {
            const message: ?[]u8 = std.fmt.allocPrint(
                client.allocator,
                "Go to File could not prepare the search: {s}",
                .{@errorName(err)},
            ) catch null;
            return self.emptyListing(message);
        };
        defer walker.deinit();

        self.setWalker(&walker);

        // A concurrent `beginSession`/`endSession` may have canceled the
        // session before the walker became visible to the main thread.
        if (client.session_epoch.load(.acquire) != session_epoch) {
            self.setWalker(null);
            return self.emptyListing(null);
        }

        const outcome = walker.walk() catch |err| {
            self.setWalker(null);
            if (client.session_epoch.load(.acquire) != session_epoch) {
                return self.emptyListing(null);
            }
            const message: ?[]u8 = switch (err) {
                error.RipgrepNotFound => client.allocator.dupe(u8, MISSING_RIPGREP_MESSAGE) catch null,
                error.Canceled => null,
                else => std.fmt.allocPrint(
                    client.allocator,
                    "Go to File could not run ripgrep: {s}",
                    .{@errorName(err)},
                ) catch null,
            };
            return self.emptyListing(message);
        };

        self.setWalker(null);

        adopted = true;
        return self.adoptListing(session, outcome, arena, arena_allocator);
    }

    fn adoptListing(
        self: *WorkerState,
        session: *Session,
        outcome: WalkOutcome,
        arena: *std.heap.ArenaAllocator,
        arena_allocator: Allocator,
    ) Listing {
        var mutable = outcome;
        var cache = std.array_list.Managed(CacheEntry).init(arena_allocator);
        defer cache.deinit();

        for (mutable.matches) |match| {
            const description = describeFile(arena_allocator, session, &match) catch {
                var skipped = match;
                skipped.deinit(arena_allocator);
                continue;
            };
            const path = std.fs.path.join(arena_allocator, &.{ match.base, match.relative_path }) catch {
                arena_allocator.free(description);
                var skipped = match;
                skipped.deinit(arena_allocator);
                continue;
            };
            cache.append(.{ .raw = match, .path = path, .description = description }) catch {
                arena_allocator.free(description);
                arena_allocator.free(path);
                var skipped = match;
                skipped.deinit(arena_allocator);
                continue;
            };
        }
        arena_allocator.free(mutable.matches);
        mutable.matches = &.{};

        const error_message = if (mutable.errors.len > 0)
            arena_allocator.dupe(u8, mutable.errors[0]) catch null
        else
            null;

        for (mutable.errors) |message| arena_allocator.free(message);
        arena_allocator.free(mutable.errors);
        mutable.errors = &.{};

        return .{
            .allocator = self.client.allocator,
            .cache_allocator = arena_allocator,
            .arena = arena,
            .cache = cache.toOwnedSlice() catch &.{},
            .error_message = error_message,
        };
    }

    fn computeResult(
        self: *WorkerState,
        filter: []const u8,
        session_epoch: u64,
        request_epoch: u64,
    ) ?*Result {
        const client = self.client;
        if (client.session_epoch.load(.acquire) != session_epoch or
            client.request_epoch.load(.acquire) != request_epoch)
        {
            return null;
        }

        var arena = std.heap.ArenaAllocator.init(client.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        const prepared = fuzzy_scorer.prepareQuery(arena_allocator, filter) catch return null;
        var scored = std.array_list.Managed(ScoredEntry).init(arena_allocator);

        if (prepared.normalized.len > 0) {
            for (self.cache, 0..) |*entry, index| {
                if ((index & 0xFF) == 0) {
                    if (client.session_epoch.load(.acquire) != session_epoch or
                        client.request_epoch.load(.acquire) != request_epoch)
                    {
                        return null;
                    }
                }
                const score = fuzzy_scorer.scoreItemFuzzy(
                    arena_allocator,
                    entry,
                    &prepared,
                    true,
                    CacheAccessor.accessor(),
                ) catch continue;
                if (score.score == 0) continue;
                const label_matches = convertMatches(arena_allocator, score.label_match) catch continue;
                const description_matches = convertMatches(arena_allocator, score.description_match) catch continue;
                scored.append(.{
                    .entry = entry,
                    .score = score.score,
                    .label_matches = label_matches,
                    .description_matches = description_matches,
                }) catch continue;
            }
        }

        std.mem.sort(ScoredEntry, scored.items, {}, struct {
            fn lessThan(_: void, a: ScoredEntry, b: ScoredEntry) bool {
                if (a.score != b.score) return a.score > b.score;
                const a_label = a.entry.raw.basename;
                const b_label = b.entry.raw.basename;
                if (a_label.len != b_label.len) return a_label.len < b_label.len;
                if (a.entry.path.len != b.entry.path.len) return a.entry.path.len < b.entry.path.len;
                return std.mem.lessThan(u8, a.entry.path, b.entry.path);
            }
        }.lessThan);

        const count = @min(scored.items.len, MAX_RESULTS);
        var built = std.array_list.Managed(search.FileMatch).init(client.allocator);
        var matches_owned = false;
        defer {
            if (!matches_owned) {
                for (built.items) |*match| match.deinit();
            }
            built.deinit();
        }

        for (scored.items[0..count]) |item| {
            const path = client.allocator.dupe(u8, item.entry.path) catch break;
            const label = client.allocator.dupe(u8, item.entry.raw.basename) catch {
                client.allocator.free(path);
                break;
            };
            const description = client.allocator.dupe(u8, item.entry.description) catch {
                client.allocator.free(path);
                client.allocator.free(label);
                break;
            };
            const label_matches = client.allocator.dupe(filters.Match, item.label_matches) catch {
                client.allocator.free(path);
                client.allocator.free(label);
                client.allocator.free(description);
                break;
            };
            const description_matches = client.allocator.dupe(filters.Match, item.description_matches) catch {
                client.allocator.free(path);
                client.allocator.free(label);
                client.allocator.free(description);
                client.allocator.free(label_matches);
                break;
            };
            built.append(.{
                .allocator = client.allocator,
                .path = path,
                .label = label,
                .description = description,
                .label_matches = label_matches,
                .description_matches = description_matches,
            }) catch {
                client.allocator.free(path);
                client.allocator.free(label);
                client.allocator.free(description);
                client.allocator.free(label_matches);
                client.allocator.free(description_matches);
                break;
            };
        }

        const matches = built.toOwnedSlice() catch return null;
        matches_owned = true;

        const result = client.allocator.create(Result) catch {
            for (matches) |*match| match.deinit();
            client.allocator.free(matches);
            return null;
        };
        const filter_copy = client.allocator.dupe(u8, filter) catch {
            client.allocator.destroy(result);
            for (matches) |*match| match.deinit();
            client.allocator.free(matches);
            return null;
        };
        var error_message: ?[]u8 = null;
        if (self.cache_error) |message| {
            if (!self.error_announced) error_message = client.allocator.dupe(u8, message) catch null;
        }
        result.* = .{
            .allocator = client.allocator,
            .filter = filter_copy,
            .matches = matches,
            .error_message = error_message,
        };

        if (client.session_epoch.load(.acquire) != session_epoch or
            client.request_epoch.load(.acquire) != request_epoch)
        {
            result.deinit();
            client.allocator.destroy(result);
            return null;
        }
        if (result.error_message != null) self.error_announced = true;
        return result;
    }
};

const WorkerHooks = struct {
    pub const State = WorkerState;

    pub fn setup(state: *State, client: *FileSearchWorker, io: Io, port: SearchWorker.ParentPort) void {
        state.* = .{
            .client = client,
            .io = io,
            .port = port,
            .cache_allocator = client.allocator,
        };
    }

    pub fn run(state: *State) void {
        var buffer: [16]Command = undefined;
        while (true) {
            const count = state.port.receiveBatch(state.io, &buffer) catch return;
            for (buffer[0..count]) |*command| state.processCommand(command);
            while (true) {
                const maybe_command = state.port.tryReceive(state.io) catch |err| switch (err) {
                    error.Closed => return,
                };
                const command = maybe_command orelse break;
                var owned = command;
                state.processCommand(&owned);
            }
        }
    }

    pub fn teardown(state: *State) void {
        state.clearState();
    }
};

/// `std.process.spawn` resolves bare executable names against the `Io`'s
/// environment, so the worker's dedicated instance must carry the process
/// environment to find `rg` on `PATH`.
fn processEnviron() std.process.Environ {
    return switch (builtin.os.tag) {
        .windows => .{ .block = .global },
        else => if (builtin.link_libc)
            .{ .block = .{ .slice = @ptrCast(@as([:null]?[*:0]u8, std.mem.span(std.c.environ))) } }
        else
            .empty,
    };
}

const ScoredEntry = struct {
    entry: *CacheEntry,
    score: i64,
    label_matches: []filters.Match,
    description_matches: []filters.Match,
};

const CacheAccessor = struct {
    fn accessor() fuzzy_scorer.ItemAccessor {
        return .{
            .context = @ptrFromInt(@alignOf(usize)),
            .get_item_label = label,
            .get_item_description = description,
            .get_item_path = path,
        };
    }

    fn label(_: *anyopaque, item: *const anyopaque) ?[]const u8 {
        const entry: *const CacheEntry = @ptrCast(@alignCast(item));
        return entry.raw.basename;
    }

    fn description(_: *anyopaque, item: *const anyopaque) ?[]const u8 {
        const entry: *const CacheEntry = @ptrCast(@alignCast(item));
        return entry.description;
    }

    fn path(_: *anyopaque, item: *const anyopaque) ?[]const u8 {
        const entry: *const CacheEntry = @ptrCast(@alignCast(item));
        return entry.path;
    }
};

fn convertMatches(allocator: Allocator, matches: ?[]const fuzzy_scorer.Match) ![]filters.Match {
    const source = matches orelse return allocator.alloc(filters.Match, 0);
    const result = try allocator.alloc(filters.Match, source.len);
    for (source, 0..) |match, index| {
        result[index] = .{ .start = match.start, .end = match.end };
    }
    return result;
}

fn describeFile(allocator: Allocator, session: *const Session, match: *const search.RawFileMatch) ![]u8 {
    const directory = relativeDirectory(match.base, match.relative_path);
    if (session.folders.len > 1) {
        const name = folderName(session, match.base) orelse "";
        if (directory.len == 0) return allocator.dupe(u8, name);
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ name, directory });
    }
    return allocator.dupe(u8, directory);
}

fn folderName(session: *const Session, base: []const u8) ?[]const u8 {
    for (session.folders) |folder| {
        if (std.mem.eql(u8, folder.resource, base)) return folder.name;
    }
    return null;
}

/// The relative directory that contains `relative_path`; empty for a root file.
fn relativeDirectory(base: []const u8, relative_path: []const u8) []const u8 {
    _ = base;
    var index = relative_path.len;
    while (index > 0) : (index -= 1) {
        const ch = relative_path[index - 1];
        if (ch == '/' or ch == '\\') return relative_path[0 .. index - 1];
    }
    return "";
}
