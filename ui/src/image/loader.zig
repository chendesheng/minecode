//! Image loading for the ui DOM: the browser's image pipeline.
//!
//! An `img` element gets a source (`Node.setSrc`); this store resolves it
//! against the document's base path, reads or fetches the bytes, decodes them
//! (`decode.zig`), caches the result by resolved source, and prepares the kitty
//! upload and placement. The painter then writes placeholder cells, exactly as
//! a browser resolves `<img src>` and paints the decoded bitmap.
//!
//! Like WebKit image drawing, painting a visible GIF requests playback.
//! The terminal adaptation edits one kitty canvas. Appending even tiny
//! frames would consume a full canvas per frame in Ghostty. A window
//! fiber decodes one update ahead and sleeps until its presentation time.
//! The compressed source and root are sufficient for replay and reset.
//!
//! `setSrc` takes a `ui.WorkerIo`: the load runs as a fiber,
//! blocking file/network I/O suspends to the worker while the completion
//! resumes on the window thread, so the cache, terminal runtime and layout can
//! be touched safely. Like WebKit's DocumentLoader stopping subresources on
//! detach, the store cancels the outgoing runtime's loads. Fetches retain the
//! cache while suspended, so changing scenes need not wait for the network.
//! A plain `std.Io` performs the load inline on the caller's thread, which is
//! convenient for tests and offline tools.
//!
//! The library does not force a network policy: the default remote fetch uses
//! `std.http` with no proxy or deadline, and a host can install `remote_fetch`
//! (for example the workbench's ported `RequestService`, with its proxy
//! settings and 30 s deadline) to keep platform policy at the platform
//! boundary. Remote responses go through the runtime's HTTP cache
//! (`net/http_cache.zig`): fresh responses are served with their `Age`, stale
//! ones are revalidated with `If-None-Match`/`If-Modified-Since`, and a 304
//! updates the stored headers. File paths and `data:` URLs are handled here.
//! Like WebKit's URL::fileSystemPath, decode file URLs before converting
//! drive paths to native Windows paths. Plain paths bypass URL conversion.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const decode = @import("decode.zig");
const http_cache = @import("../net/http_cache.zig");
const kitty = @import("../terminal/image.zig");
const WorkerIo = @import("../runtime/worker_io.zig").WorkerIo;

pub const Wake = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque) void,
};

/// A remote transport for image sources, including status and headers so the
/// HTTP cache can apply WebKit's store/reuse policy. It runs on a worker thread
/// (or inline for a plain `std.Io`) and returns owned headers and body.
pub const Fetch = http_cache.Fetch;
pub const FetchRequest = http_cache.Request;
pub const FetchResponse = http_cache.Response;

pub const Status = enum { unknown, loading, ready, failed };

pub const ImageCells = kitty.FittedCells;

/// One decoded source, cached for the document's lifetime. `payload` is kept so
/// a cleared terminal or protocol change can re-upload without reading again.
pub const Entry = struct {
    /// Normalized source (absolute file path, URL, or `data:` URL).
    src: []u8,
    width_px: usize,
    height_px: usize,
    payload: decode.Payload,
    animation: ?decode.Animation = null,
    /// True once the first pass reaches its last frame.
    animation_complete: bool = true,
    animation_started: bool = false,
    animation_finished: bool = false,
    client: kitty.AnimationClient = .{ .presented = Store.presented },
    stream: ?decode.Stream = null,
    deadline_ms: i64 = 0,
    passes: usize = 0,
    playback: Io.Group = .init,
    owner: *Store,
    image_id: u32 = 0,
    placement_id: u32 = 0,
    uploaded: bool = false,
    has_placement: bool = false,
    placed_cols: usize = 0,
    placed_rows: usize = 0,
};

pub const Store = struct {
    allocator: Allocator,
    base_path: []u8 = &.{},
    runtime_listener: kitty.RuntimeListener = .{ .changed = runtimeChanged, .will_destroy = runtimeWillDestroy },
    remote_fetch: ?Fetch = null,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Raw `src` (trimmed) to normalized key, so repeated `src` lookups do not
    /// re-resolve or re-allocate.
    keys: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Keys belong to the loads. Detaching removes their registrations while
    /// the fibers still own their keys until the workers return.
    loading: std.StringHashMapUnmanaged(void) = .empty,
    failed: std.StringHashMapUnmanaged(void) = .empty,
    group: Io.Group = .init,
    group_io: ?Io = null,
    on_change: ?Wake = null,
    /// Recalculate virtual document geometry synchronously when physical
    /// cell metrics or protocol support change, independently of load jobs.
    on_runtime_change: ?Wake = null,
    /// Called when a streaming animation uploads new terminal frame commands.
    /// Hosts with their own frame scheduler use this to request a render that
    /// flushes `ui.image.Runtime`.
    on_animation_frame: ?Wake = null,
    layout_invalidated: ?Wake = null,
    generation: u64 = 0,

    pub fn init(allocator: Allocator, runtime: ?*kitty.Runtime, base_path: []const u8) !*Store {
        const self = try allocator.create(Store);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator };
        if (base_path.len > 0) self.base_path = try allocator.dupe(u8, base_path);
        self.runtime_listener.attach(runtime);
        return self;
    }

    pub fn deinit(self: *Store) void {
        // Detach the host callbacks before canceling pending loads: a task that
        // finishes while the owner tears down must not schedule frame work.
        self.on_change = null;
        self.on_runtime_change = null;
        self.on_animation_frame = null;
        self.layout_invalidated = null;
        if (self.group_io) |io| self.group.cancel(io);
        self.clearEntries();
        self.runtime_listener.attach(null);
        self.entries.deinit(self.allocator);
        var key_it = self.keys.iterator();
        while (key_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.keys.deinit(self.allocator);
        self.clearFailed();
        self.failed.deinit(self.allocator);
        std.debug.assert(self.loading.count() == 0);
        self.loading.deinit(self.allocator);
        if (self.base_path.len > 0) self.allocator.free(self.base_path);
        self.allocator.destroy(self);
    }

    fn runtimeChanged(listener: *kitty.RuntimeListener) void {
        const self: *Store = @fieldParentPtr("runtime_listener", listener);
        self.invalidateTerminal();
        if (self.on_runtime_change) |wake| wake.notify(wake.context);
    }

    fn runtimeWillDestroy(listener: *kitty.RuntimeListener) void {
        const self: *Store = @fieldParentPtr("runtime_listener", listener);
        self.detachLoads();
    }

    fn detachLoads(self: *Store) void {
        const io = self.group_io orelse return;
        WorkerIo.cancelCurrentTasks(io, &self.group);
        self.loading.clearRetainingCapacity();
    }

    pub fn imageRuntime(self: *const Store) ?*kitty.Runtime {
        return self.runtime_listener.runtime;
    }

    pub fn setRuntime(self: *Store, runtime: ?*kitty.Runtime) void {
        if (self.imageRuntime() == runtime) return;
        // A different terminal runtime owns a different id space; drop the old
        // uploads on the old runtime before adopting the new one.
        self.detachLoads();
        self.clearEntries();
        self.runtime_listener.attach(runtime);
        self.invalidateLayout();
    }

    /// Replaces the base path used to resolve relative sources. Cached sources
    /// (and their terminal images) are dropped because their keys change.
    pub fn setBasePath(self: *Store, base_path: []const u8) !void {
        if (std.mem.eql(u8, self.base_path, base_path)) return;
        const replacement = try self.allocator.dupe(u8, base_path);
        if (self.base_path.len > 0) self.allocator.free(self.base_path);
        self.base_path = replacement;
        var key_it = self.keys.iterator();
        while (key_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.keys.clearRetainingCapacity();
        self.clearEntries();
        self.clearFailed();
        self.invalidateLayout();
    }

    pub fn setOnChange(self: *Store, wake: ?Wake) void {
        self.on_change = wake;
    }

    pub fn setOnAnimationFrame(self: *Store, wake: ?Wake) void {
        self.on_animation_frame = wake;
    }

    /// Called on the document thread after a load changed the cache. The
    /// surface registers a box-tree invalidator here; `on_change` lets the host
    /// schedule a frame.
    pub fn setLayoutInvalidator(self: *Store, wake: ?Wake) void {
        self.layout_invalidated = wake;
    }

    pub fn setRemoteFetch(self: *Store, fetch: ?Fetch) void {
        self.remote_fetch = fetch;
    }

    /// Normalizes `src` once and remembers the mapping.
    pub fn keyFor(self: *Store, src: []const u8) !?[]const u8 {
        const trimmed = std.mem.trim(u8, src, " \t\r\n");
        if (trimmed.len == 0) return null;
        if (self.keys.get(trimmed)) |key| return key;
        const key = (try self.normalize(self.allocator, trimmed)) orelse return null;
        errdefer self.allocator.free(key);
        const owned_src = try self.allocator.dupe(u8, trimmed);
        errdefer self.allocator.free(owned_src);
        try self.keys.put(self.allocator, owned_src, key);
        return key;
    }

    pub fn entryForKey(self: *Store, key: []const u8) ?*Entry {
        return self.entries.get(key);
    }

    pub fn hasKey(self: *const Store, key: []const u8) bool {
        return self.entries.contains(key);
    }

    pub fn entryForSrc(self: *Store, src: []const u8) ?*Entry {
        const key = (self.keyFor(src) catch return null) orelse return null;
        return self.entries.get(key);
    }

    pub fn statusForSrc(self: *Store, src: []const u8) Status {
        const key = (self.keyFor(src) catch return .failed) orelse return .failed;
        return self.statusForKey(key);
    }

    fn statusForKey(self: *const Store, key: []const u8) Status {
        if (self.entries.contains(key)) return .ready;
        if (self.loading.contains(key)) return .loading;
        if (self.failed.contains(key)) return .failed;
        return .unknown;
    }

    /// Requests a source. With a window Io the read/fetch/decode runs as a
    /// fiber and the result arrives through `on_change`; any other Io performs
    /// the load inline before returning.
    pub fn request(self: *Store, src: []const u8, io: Io) Status {
        const key = self.keyFor(src) catch return .failed;
        const resolved = key orelse return .failed;
        if (self.entries.contains(resolved)) return .ready;
        if (self.loading.contains(resolved)) return .loading;
        if (self.failed.contains(resolved)) return .failed;

        const owned_key = self.allocator.dupe(u8, resolved) catch return .failed;
        self.loading.put(self.allocator, owned_key, {}) catch {
            self.allocator.free(owned_key);
            return .failed;
        };

        if (WorkerIo.isWorkerIo(io)) {
            self.group_io = io;
            self.group.concurrent(io, runAsyncLoad, .{ self, owned_key, io }) catch {
                _ = self.loading.fetchRemove(owned_key);
                self.allocator.free(owned_key);
                self.markFailed(resolved);
                return .failed;
            };
            return .loading;
        }

        const decoded = load(self, self.allocator, resolved, io) catch |err| switch (err) {
            error.OutOfMemory => {
                self.failLoading(owned_key);
                return .failed;
            },
            else => {
                self.failLoading(owned_key);
                self.markFailed(resolved);
                return .failed;
            },
        };
        self.finish(owned_key, resolved, decoded);
        return if (self.entries.contains(resolved)) .ready else .failed;
    }

    /// Uploads the entry on the terminal runtime when needed and returns the
    /// kitty image id, or 0 when the terminal cannot render images.
    pub fn ensureUploaded(self: *Store, entry: *Entry) !u32 {
        const runtime = self.imageRuntime() orelse return 0;
        if (!runtime.enabled()) return 0;
        if (entry.image_id == 0) entry.image_id = runtime.allocId();
        if (entry.placement_id == 0) entry.placement_id = runtime.allocId();
        if (!entry.uploaded) {
            switch (entry.payload) {
                .png => |bytes| try runtime.transmitPng(entry.image_id, bytes),
                .rgba => |bytes| try runtime.transmitRgba(entry.image_id, entry.width_px, entry.height_px, bytes),
            }
            entry.uploaded = true;
            if (entry.animation != null and self.group_io != null)
                try runtime.animations.put(runtime.allocator, entry.image_id, &entry.client);
        }
        return entry.image_id;
    }

    fn presented(client: *kitty.AnimationClient) void {
        const entry: *Entry = @fieldParentPtr("client", client);
        if (entry.animation_started) return;
        if (!client.visible or entry.animation_finished) return releaseStream(entry);
        const io = entry.owner.group_io orelse return;
        entry.playback.concurrent(io, play, .{ entry, io }) catch return releaseStream(entry);
        entry.animation_started = true;
    }

    fn stopPlayback(self: *Store, entry: *Entry) void {
        if (entry.animation == null) return;
        if (self.imageRuntime()) |runtime| runtime.untrackAnimation(entry.image_id);
        if (self.group_io) |io| entry.playback.cancel(io);
        releaseStream(entry);
        entry.passes = 0;
    }

    fn releaseStream(entry: *Entry) void {
        if (entry.stream) |*stream| stream.deinit();
        entry.stream = null;
        entry.deadline_ms = 0;
    }

    fn play(entry: *Entry, io: Io) Io.Cancelable!void {
        defer {
            entry.animation_started = false;
            if (!entry.client.queued or entry.animation_finished) releaseStream(entry);
        }
        playVisible(entry, io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // A corrupt later scene leaves the last good canvas on screen.
            else => entry.animation_finished = true,
        };
    }

    fn playVisible(entry: *Entry, io: Io) !void {
        const self = entry.owner;
        const animation = &entry.animation.?;
        try io.checkCancel();
        if (!entry.client.visible) return;
        const restart = entry.stream == null and animation.loaded != 0;
        if (entry.deadline_ms == 0) {
            entry.deadline_ms = Io.Timestamp.now(io, .awake).toMilliseconds();
            if (!restart) entry.deadline_ms += animation.root_delay_ms;
        }

        // Decode one frame ahead. The next turn starts after the host has
        // written this update, so a stalled writer cannot accumulate frames.
        var frame = decode.Frame{ .payload = entry.payload, .delay_ms = animation.root_delay_ms };
        if (!restart) {
            if (entry.stream == null) {
                entry.stream = try WorkerIo.workerCall(io, decode.initStream, .{ self.allocator, animation.source });
                entry.stream.?.skipRoot();
                if (!entry.client.visible) return;
            }
            frame = (try WorkerIo.workerCall(io, decode.Stream.nextUpload, .{ &entry.stream.?, self.allocator })) orelse return error.CorruptImage;
        }
        defer if (!restart) freePayload(self.allocator, frame.payload);
        if (!entry.client.visible) return;
        const remaining = entry.deadline_ms - Io.Timestamp.now(io, .awake).toMilliseconds();
        if (remaining > 0) try io.sleep(.fromMilliseconds(remaining), .awake);
        try io.checkCancel();
        if (!entry.client.visible) return;
        try self.updateCanvas(entry, frame.payload, frame.patch);
        animation.loaded = if (restart) 0 else animation.loaded + 1;
        if (animation.loaded + 1 == animation.frame_count) {
            entry.stream.?.deinit();
            entry.stream = null;
            entry.animation_complete = true;
            entry.passes += 1;
            entry.animation_finished = animation.iterations != 0 and entry.passes >= animation.iterations;
        }
        // Include decode time in the current gap and rebase after a stall.
        entry.deadline_ms = @max(entry.deadline_ms + frame.delay_ms, Io.Timestamp.now(io, .awake).toMilliseconds());
        self.notifyAnimationFrame();
    }

    fn updateCanvas(self: *Store, entry: *Entry, payload: decode.Payload, patch: ?decode.Frame.Rect) !void {
        const runtime = self.imageRuntime() orelse return error.Detached;
        switch (payload) {
            .png => |bytes| try runtime.updatePng(entry.image_id, bytes, if (patch) |r| r.x else 0, if (patch) |r| r.y else 0),
            .rgba => |bytes| try runtime.updateRgba(entry.image_id, entry.width_px, entry.height_px, bytes),
        }
        runtime.afterFlush(&entry.client);
    }

    /// Declares the virtual placement for the rendered `cols x rows` grid. The
    /// painter calls this before writing placeholder cells; a grid change
    /// replaces the previous placement.
    pub fn ensurePlaced(self: *Store, entry: *Entry, cols: usize, rows: usize) !void {
        const runtime = self.imageRuntime() orelse return;
        if (!runtime.enabled() or entry.image_id == 0) return;
        const max_cells = kitty.max_grid_index + 1;
        const wanted_cols = std.math.clamp(cols, 1, max_cells);
        const wanted_rows = std.math.clamp(rows, 1, max_cells);
        if (entry.has_placement and entry.placed_cols == wanted_cols and entry.placed_rows == wanted_rows) return;
        if (entry.has_placement) try runtime.removePlacement(entry.image_id, entry.placement_id);
        try runtime.placeVirtual(entry.image_id, entry.placement_id, wanted_cols, wanted_rows);
        entry.has_placement = true;
        entry.placed_cols = wanted_cols;
        entry.placed_rows = wanted_rows;
    }

    /// Intrinsic content size in terminal cells, or null when no runtime can
    /// render the image (the element then paints its `alt` text).
    pub fn intrinsicCells(self: *const Store, entry: *const Entry) ?ImageCells {
        const runtime = self.imageRuntime() orelse return null;
        if (!runtime.enabled()) return null;
        return kitty.fitCells(entry.width_px, entry.height_px, runtime.cell_width_px, runtime.cell_height_px, kitty.max_grid_index + 1);
    }

    /// Drops terminal placements and upload state; the retained payload is
    /// re-uploaded by the next paint. Used after a terminal clear, a resize that
    /// invalidates kits, or a protocol change.
    pub fn invalidateTerminal(self: *Store) void {
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry_ptr| {
            const entry = entry_ptr.*;
            self.stopPlayback(entry);
            if (self.imageRuntime()) |runtime| {
                if (runtime.enabled() and entry.has_placement) {
                    runtime.removePlacement(entry.image_id, entry.placement_id) catch {};
                }
                if (runtime.enabled() and entry.uploaded) runtime.deleteImage(entry.image_id) catch {};
            }
            entry.uploaded = false;
            entry.has_placement = false;
            if (entry.animation) |*animation| animation.loaded = 0;
            entry.animation_started = false;
            entry.animation_finished = false;
            entry.image_id = 0;
            entry.placement_id = 0;
            entry.placed_cols = 0;
            entry.placed_rows = 0;
        }
        self.invalidateLayout();
    }

    /// Cancels in-flight loads, for host shutdown. Completed entries stay
    /// cached; the store may still start new loads afterwards.
    pub fn cancelPending(self: *Store) void {
        const io = self.group_io orelse return;
        self.group.cancel(io);
        var entries = self.entries.valueIterator();
        while (entries.next()) |entry| entry.*.playback.cancel(io);
    }

    /// Forgets one source so the next request reads it again (file changes).
    pub fn invalidateSrc(self: *Store, src: []const u8) void {
        const key = (self.keyFor(src) catch return) orelse return;
        if (self.entries.fetchRemove(key)) |kv| {
            self.destroyEntry(kv.value);
        }
        if (self.failed.fetchRemove(key)) |kv| self.allocator.free(kv.key);
        self.invalidateLayout();
    }

    fn destroyEntry(self: *Store, entry: *Entry) void {
        self.stopPlayback(entry);
        if (self.imageRuntime()) |runtime| {
            if (runtime.enabled()) {
                if (entry.has_placement) runtime.removePlacement(entry.image_id, entry.placement_id) catch {};
                if (entry.uploaded) runtime.deleteImage(entry.image_id) catch {};
            }
        }
        switch (entry.payload) {
            .png => |bytes| self.allocator.free(bytes),
            .rgba => |bytes| self.allocator.free(bytes),
        }
        if (entry.animation) |*animation| animation.deinit(self.allocator);
        self.allocator.free(entry.src);
        self.allocator.destroy(entry);
    }

    fn clearEntries(self: *Store) void {
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry_ptr| self.destroyEntry(entry_ptr.*);
        self.entries.clearRetainingCapacity();
    }

    fn clearFailed(self: *Store) void {
        var iterator = self.failed.keyIterator();
        while (iterator.next()) |key| self.allocator.free(key.*);
        self.failed.clearRetainingCapacity();
    }

    fn failLoading(self: *Store, owned_key: []u8) void {
        // A new runtime may already be loading the same URL.
        if (self.loading.getKey(owned_key)) |current| {
            if (current.ptr == owned_key.ptr) _ = self.loading.remove(owned_key);
        }
        self.allocator.free(owned_key);
    }

    fn markFailed(self: *Store, key: []const u8) void {
        if (self.failed.count() >= 64) return;
        const copy = self.allocator.dupe(u8, key) catch return;
        self.failed.put(self.allocator, copy, {}) catch self.allocator.free(copy);
        self.generation +%= 1;
        self.invalidateLayout();
    }

    /// Adopt a source already read and decoded by a host, such as a file
    /// preview. The store takes ownership only on success. The caller supplies
    /// a unique resolved key and the window Io for visible animation playback.
    pub fn adoptDecoded(self: *Store, key: []const u8, decoded: decode.Decoded, io: ?Io) !*Entry {
        if (self.entries.contains(key)) return error.DuplicateSource;
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{
            .src = try self.allocator.dupe(u8, key),
            .width_px = decoded.width,
            .height_px = decoded.height,
            .payload = decoded.payload,
            .animation = decoded.animation,
            .animation_complete = decoded.animation == null,
            .owner = self,
        };
        errdefer self.allocator.free(entry.src);
        try self.entries.putNoClobber(self.allocator, entry.src, entry);
        if (io) |window_io| {
            if (WorkerIo.isWorkerIo(window_io)) self.group_io = window_io;
        }
        return entry;
    }

    fn finish(self: *Store, owned_key: []u8, key: []const u8, decoded: decode.Decoded) void {
        _ = self.loading.fetchRemove(owned_key);
        defer self.allocator.free(owned_key);
        const entry = self.adoptDecoded(key, decoded, self.group_io) catch {
            var owned = decoded;
            owned.deinit(self.allocator);
            return;
        };
        if (self.imageRuntime()) |runtime| {
            if (runtime.enabled() and entry.animation == null) {
                _ = self.ensureUploaded(entry) catch {};
            }
        }
        self.generation +%= 1;
        if (self.on_change) |wake| wake.notify(wake.context);
        self.invalidateLayout();
    }

    fn invalidateLayout(self: *Store) void {
        if (self.layout_invalidated) |wake| wake.notify(wake.context);
    }

    fn runAsyncLoad(self: *Store, owned_key: []u8, io: Io) Io.Cancelable!void {
        errdefer self.failLoading(owned_key);
        try io.checkCancel();
        var decoded = self.load(self.allocator, owned_key, io) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            try io.checkCancel();
            self.markFailed(owned_key);
            self.failLoading(owned_key);
            return;
        };
        // A worker can finish successfully even after cancellation was requested.
        errdefer decoded.deinit(self.allocator);
        try io.checkCancel();
        self.finish(owned_key, owned_key, decoded);
    }

    fn notifyAnimationFrame(self: *Store) void {
        if (self.on_animation_frame) |wake| wake.notify(wake.context);
    }

    fn load(self: *Store, allocator: Allocator, key: []const u8, io: Io) !decode.Decoded {
        const bytes = try self.readBytes(allocator, key, io);
        defer allocator.free(bytes);
        if (WorkerIo.isWorkerIo(io)) try io.checkCancel();
        if (bytes.len == 0) return error.Empty;
        if (bytes.len > decode.max_file_bytes) return error.ImageTooLarge;
        return WorkerIo.workerCall(io, decode.decodeForDisplay, .{ allocator, bytes });
    }

    fn freePayload(allocator: Allocator, payload: decode.Payload) void {
        switch (payload) {
            .png => |value| allocator.free(value),
            .rgba => |value| allocator.free(value),
        }
    }

    fn readBytes(self: *Store, allocator: Allocator, key: []const u8, io: Io) ![]u8 {
        if (std.mem.startsWith(u8, key, "data:")) return decodeDataUrl(allocator, key);
        if (isRemote(key)) {
            const transport = self.remote_fetch orelse Fetch{ .context = self, .fetch = httpFetch };
            const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
            if (try self.httpCache(io)) |cache| {
                var response = try cache.fetch(allocator, io, transport, key, &.{}, now_ms);
                defer response.deinit(allocator);
                if (!(response.status >= 200 and response.status < 300)) return error.HttpStatus;
                if (response.body.len == 0) return error.Empty;
                if (response.body.len > decode.max_file_bytes) return error.ImageTooLarge;
                return allocator.dupe(u8, response.body);
            }
            // No runtime, so no shared cache: still keep the blocking transport
            // on the worker.
            var response = try WorkerIo.workerCall(io, callFetch, .{
                transport,
                allocator,
                WorkerIo.backingIo(io),
                FetchRequest{ .url = key, .headers = &.{} },
            });
            defer response.deinit(allocator);
            if (!(response.status >= 200 and response.status < 300)) return error.HttpStatus;
            if (response.body.len == 0) return error.Empty;
            if (response.body.len > decode.max_file_bytes) return error.ImageTooLarge;
            return allocator.dupe(u8, response.body);
        }
        const file = try Io.Dir.cwd().readFileAlloc(io, key, allocator, .limited(decode.max_file_bytes));
        return file;
    }

    /// The HTTP cache is owned by the runtime so every store on that runtime
    /// shares responses (all Markdown previews in a window, for example).
    fn httpCache(self: *Store, io: Io) Io.Cancelable!?*http_cache.Cache {
        const runtime = self.imageRuntime() orelse return null;
        // Remote image loads run concurrently on the worker group. Creating the
        // shared cache with a plain null check lets two loads allocate a cache
        // each; the last write wins and the other cache (and its stored
        // responses) leaks. Publish one candidate atomically and destroy the
        // losers.
        if (@atomicLoad(?*http_cache.Cache, &runtime.http_cache, .acquire)) |cache| return cache;
        const created = http_cache.Cache.init(runtime.allocator, http_cache.default_max_bytes, io) catch return null;
        // Initializing the random salt can suspend before publication. The
        // old runtime may already have been destroyed when the fiber resumes.
        errdefer created.deinit();
        if (WorkerIo.isWorkerIo(io)) try io.checkCancel();
        return runtime.publishHttpCache(created);
    }

    fn callFetch(fetch: Fetch, allocator: Allocator, io: Io, fetch_request: FetchRequest) anyerror!FetchResponse {
        return fetch.fetch(fetch.context, allocator, io, fetch_request);
    }

    fn httpFetch(_: *anyopaque, allocator: Allocator, io: Io, fetch_request: FetchRequest) anyerror!FetchResponse {
        var client: std.http.Client = .{ .allocator = allocator, .io = io };
        defer client.deinit();
        const uri = try std.Uri.parse(fetch_request.url);
        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(allocator);
        for (fetch_request.headers) |header| {
            try extra.append(allocator, .{ .name = header.name, .value = header.value });
        }
        var req = try client.request(.GET, uri, .{
            .redirect_behavior = .init(3),
            .extra_headers = extra.items,
            .headers = .{ .accept_encoding = .omit },
        });
        defer req.deinit();
        try req.sendBodiless();
        var redirect_buffer: [16 * 1024]u8 = undefined;
        var response = try req.receiveHead(&redirect_buffer);
        var headers = http_cache.HeaderList.init(allocator);
        errdefer headers.deinit();
        var iterator = response.head.iterateHeaders();
        while (iterator.next()) |header| try headers.append(header.name, header.value);
        const body = if (response.request.method.responseHasBody()) blk: {
            const reader = response.reader(&.{});
            break :blk reader.allocRemaining(allocator, .limited(decode.max_file_bytes)) catch |err| switch (err) {
                error.StreamTooLong => return error.ImageTooLarge,
                error.OutOfMemory => return error.OutOfMemory,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
        } else try allocator.alloc(u8, 0);
        return .{
            .status = @intCast(@backingInt(response.head.status)),
            .headers = headers,
            .body = body,
        };
    }

    fn isRemote(key: []const u8) bool {
        return std.mem.startsWith(u8, key, "http://") or std.mem.startsWith(u8, key, "https://");
    }

    fn normalize(self: *Store, allocator: Allocator, src: []const u8) !?[]u8 {
        if (std.mem.startsWith(u8, src, "data:")) return try allocator.dupe(u8, src);
        if (isRemote(src)) return try allocator.dupe(u8, src);
        var raw = src;
        const file_url = std.mem.startsWith(u8, raw, "file://");
        if (file_url) {
            raw = raw["file://".len..];
            if (std.mem.startsWith(u8, raw, "localhost/")) raw = raw["localhost".len..];
        } else if (hasScheme(raw)) {
            return null;
        }
        const end = std.mem.indexOfAny(u8, raw, "?#") orelse raw.len;
        raw = raw[0..end];
        if (raw.len == 0) return null;
        const percent_decoded = try percentDecode(allocator, raw);
        defer allocator.free(percent_decoded);
        if (percent_decoded.len == 0) return null;
        var path: []const u8 = percent_decoded;
        if (@import("builtin").os.tag == .windows and file_url and path[0] == '/' and
            std.fs.path.parsePathWindows(u8, path[1..]).kind == .drive_absolute)
        {
            path = path[1..];
        }
        if (self.base_path.len == 0 or std.fs.path.isAbsolute(path)) {
            return try std.fs.path.resolve(allocator, &.{path});
        }
        return try std.fs.path.resolve(allocator, &.{ self.base_path, path });
    }
};

fn hasScheme(src: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, src, ':') orelse return false;
    if (colon == 0) return false;
    if (std.mem.indexOfAny(u8, src[0..colon], "/\\") != null) return false;
    for (src[0..colon], 0..) |ch, index| {
        if (index == 0) {
            if (!std.ascii.isAlphabetic(ch)) return false;
        } else if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') {
            return false;
        }
    }
    // A single letter followed by a colon is a Windows drive, not a scheme.
    return colon > 1;
}

fn percentDecode(allocator: Allocator, text: []const u8) ![]u8 {
    const output = try allocator.alloc(u8, text.len);
    errdefer allocator.free(output);
    var source: usize = 0;
    var target: usize = 0;
    while (source < text.len) {
        if (text[source] == '%' and source + 2 < text.len) {
            const high = std.fmt.charToDigit(text[source + 1], 16) catch {
                output[target] = text[source];
                source += 1;
                target += 1;
                continue;
            };
            const low = std.fmt.charToDigit(text[source + 2], 16) catch {
                output[target] = text[source];
                source += 1;
                target += 1;
                continue;
            };
            output[target] = (high << 4) | low;
            source += 3;
            target += 1;
            continue;
        }
        output[target] = text[source];
        source += 1;
        target += 1;
    }
    return allocator.realloc(output, target);
}

fn decodeDataUrl(allocator: Allocator, url: []const u8) ![]u8 {
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return error.InvalidDataUrl;
    const metadata = url["data:".len..comma];
    const body = url[comma + 1 ..];
    if (body.len > decode.max_file_bytes) return error.ImageTooLarge;
    if (std.mem.endsWith(u8, metadata, ";base64")) {
        const size = std.base64.standard.Decoder.calcSizeForSlice(body) catch return error.InvalidDataUrl;
        if (size > decode.max_file_bytes) return error.ImageTooLarge;
        const output = try allocator.alloc(u8, size);
        errdefer allocator.free(output);
        std.base64.standard.Decoder.decode(output, body) catch return error.InvalidDataUrl;
        return output;
    }
    return percentDecode(allocator, body);
}
