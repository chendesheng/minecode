//! HTTP response cache for image sources.
//!
//! The policy is a port of WebKit's `CacheValidation` and the relevant
//! `NetworkCache` decisions: `Cache-Control` parsing, current age, freshness
//! lifetime, `Vary` matching, cacheability by status code, the store decision,
//! the reuse/validate decision and the header merge after a 304. Storage is a
//! private, memory-only LRU keyed by URL with a `Vary` variant per entry, like
//! a browser's private memory cache and unlike its disk cache: the terminal has
//! no website-data directory, quota manager or partition model.
//!
//! Deliberate omissions from WebKit: disk storage and its index/blob format,
//! speculative loads, async `stale-while-revalidate` (the cache validates
//! synchronously instead), redirect-chain cache status (redirects are followed
//! by the transport and the final response is stored under the requested URL),
//! 206/range storage, partitioning by top-level site, and low-power/thermal
//! tuning. `Cache-Control: no-store`, `no-cache`, `must-revalidate`, `public`,
//! `immutable`, `max-age`, `max-stale`, `min-fresh` and `stale-while-revalidate`
//! are parsed; the request directives that apply to serving are honored.
//!
//! Cache metadata is protected by a mutex so the same cache can serve window
//! fibers and platform worker threads; the mutex is never held across the
//! network fetch. The fetch callback runs on the worker and receives the
//! conditional request headers. Each fetch holds a reference across suspension
//! so closing a window or scene can drop its cache without waiting for I/O.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const WorkerIo = @import("../runtime/worker_io.zig").WorkerIo;

pub const default_max_bytes: usize = 64 * 1024 * 1024;
pub const default_max_entries: usize = 256;

/// A borrowed header pair, used for request headers.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// An owned header pair, used by stored responses.
pub const OwnedHeader = struct {
    name: []u8,
    value: []u8,
};

pub const HeaderList = struct {
    allocator: Allocator,
    items: std.ArrayList(OwnedHeader) = .empty,
    /// Packed backing storage for all owned header names and values so cloning
    /// and freeing a list needs at most two allocations instead of two per header.
    storage: std.ArrayList(u8) = .empty,
    dead_bytes: u32 = 0,

    pub fn init(allocator: Allocator) HeaderList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HeaderList) void {
        self.items.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.* = undefined;
    }

    fn rebase(self: *HeaderList, old_ptr: [*]u8, new_ptr: [*]u8) void {
        if (old_ptr == new_ptr or self.items.items.len == 0) return;
        const old_base = @intFromPtr(old_ptr);
        for (self.items.items) |*header| {
            const name_off = @intFromPtr(header.name.ptr) - old_base;
            const val_off = @intFromPtr(header.value.ptr) - old_base;
            header.name = new_ptr[name_off .. name_off + header.name.len];
            header.value = new_ptr[val_off .. val_off + header.value.len];
        }
    }

    fn storageOffsetOf(self: *const HeaderList, slice: []const u8) ?usize {
        if (self.storage.items.len == 0) return null;
        const base = @intFromPtr(self.storage.items.ptr);
        const addr = @intFromPtr(slice.ptr);
        if (addr >= base and addr <= base + self.storage.items.len) {
            return addr - base;
        }
        return null;
    }

    fn maybeCompact(self: *HeaderList) void {
        if (self.dead_bytes < 256 or self.dead_bytes * 2 < self.storage.items.len) return;
        const needed = self.size();
        var next_storage: std.ArrayList(u8) = .empty;
        next_storage.ensureTotalCapacityPrecise(self.allocator, needed) catch return;
        for (self.items.items) |*header| {
            const name_start = next_storage.items.len;
            next_storage.appendSliceAssumeCapacity(header.name);
            const val_start = next_storage.items.len;
            next_storage.appendSliceAssumeCapacity(header.value);
            header.name = next_storage.items[name_start .. name_start + header.name.len];
            header.value = next_storage.items[val_start .. val_start + header.value.len];
        }
        self.storage.deinit(self.allocator);
        self.storage = next_storage;
        self.dead_bytes = 0;
    }

    pub fn append(self: *HeaderList, name: []const u8, value: []const u8) !void {
        if (self.items.capacity == 0) {
            try self.items.ensureTotalCapacityPrecise(self.allocator, 4);
        } else {
            try self.items.ensureUnusedCapacity(self.allocator, 1);
        }
        const name_alias = self.storageOffsetOf(name);
        const value_alias = self.storageOffsetOf(value);
        const old_ptr = self.storage.items.ptr;
        const old_len = self.storage.items.len;
        const needed = name.len + value.len;
        if (self.storage.capacity == 0) {
            try self.storage.ensureTotalCapacityPrecise(self.allocator, @max(needed, 128));
        } else {
            try self.storage.ensureUnusedCapacity(self.allocator, needed);
        }
        const new_ptr = self.storage.items.ptr;
        if (new_ptr != old_ptr) self.rebase(old_ptr, new_ptr);

        const src_name = if (name_alias) |off| self.storage.items[off .. off + name.len] else name;
        const src_value = if (value_alias) |off| self.storage.items[off .. off + value.len] else value;
        self.storage.appendSliceAssumeCapacity(src_name);
        self.storage.appendSliceAssumeCapacity(src_value);
        self.items.appendAssumeCapacity(.{
            .name = self.storage.items[old_len .. old_len + name.len],
            .value = self.storage.items[old_len + name.len .. old_len + name.len + value.len],
        });
    }

    pub fn get(self: *const HeaderList, name: []const u8) ?[]const u8 {
        for (self.items.items) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
        }
        return null;
    }

    pub fn has(self: *const HeaderList, name: []const u8) bool {
        return self.get(name) != null;
    }

    /// Replaces the first value and drops any duplicates.
    pub fn set(self: *HeaderList, name: []const u8, value: []const u8) !void {
        var first: ?usize = null;
        var index: usize = 0;
        while (index < self.items.items.len) {
            if (std.ascii.eqlIgnoreCase(self.items.items[index].name, name)) {
                if (first == null) {
                    first = index;
                    index += 1;
                } else {
                    const removed = self.items.orderedRemove(index);
                    self.dead_bytes +|= @intCast(@min(removed.name.len + removed.value.len, std.math.maxInt(u32)));
                }
            } else {
                index += 1;
            }
        }
        if (first) |position| {
            const existing = self.items.items[position].value;
            if (value.len <= existing.len) {
                if (value.len > 0) std.mem.copyForwards(u8, existing[0..value.len], value);
                self.dead_bytes +|= @intCast(@min(existing.len - value.len, std.math.maxInt(u32)));
                self.items.items[position].value = existing[0..value.len];
                self.maybeCompact();
                return;
            }
            const value_alias = self.storageOffsetOf(value);
            const old_ptr = self.storage.items.ptr;
            const old_len = self.storage.items.len;
            try self.storage.ensureUnusedCapacity(self.allocator, value.len);
            const new_ptr = self.storage.items.ptr;
            if (new_ptr != old_ptr) self.rebase(old_ptr, new_ptr);
            const src_value = if (value_alias) |off| self.storage.items[off .. off + value.len] else value;
            self.storage.appendSliceAssumeCapacity(src_value);
            self.dead_bytes +|= @intCast(@min(self.items.items[position].value.len, std.math.maxInt(u32)));
            self.items.items[position].value = self.storage.items[old_len .. old_len + value.len];
            self.maybeCompact();
            return;
        }
        try self.append(name, value);
    }

    pub fn remove(self: *HeaderList, name: []const u8) void {
        var index: usize = 0;
        while (index < self.items.items.len) {
            if (std.ascii.eqlIgnoreCase(self.items.items[index].name, name)) {
                const removed = self.items.orderedRemove(index);
                self.dead_bytes +|= @intCast(@min(removed.name.len + removed.value.len, std.math.maxInt(u32)));
            } else {
                index += 1;
            }
        }
        self.maybeCompact();
    }

    pub fn clone(self: *const HeaderList, allocator: Allocator) !HeaderList {
        var result = HeaderList.init(allocator);
        errdefer result.deinit();
        const count = self.items.items.len;
        if (count == 0) return result;
        const total_bytes = self.size();
        try result.items.ensureTotalCapacityPrecise(allocator, count);
        try result.storage.ensureTotalCapacityPrecise(allocator, total_bytes);
        for (self.items.items) |header| {
            const name_start = result.storage.items.len;
            result.storage.appendSliceAssumeCapacity(header.name);
            const val_start = result.storage.items.len;
            result.storage.appendSliceAssumeCapacity(header.value);
            result.items.appendAssumeCapacity(.{
                .name = result.storage.items[name_start .. name_start + header.name.len],
                .value = result.storage.items[val_start .. val_start + header.value.len],
            });
        }
        return result;
    }

    /// Clones headers with exact capacity while updating or appending `age` in
    /// a single pass (two allocations total).
    fn cloneWithAge(self: *const HeaderList, allocator: Allocator, age_value: []const u8) !HeaderList {
        var result = HeaderList.init(allocator);
        errdefer result.deinit();
        var item_count: usize = 0;
        var total_bytes: usize = 0;
        var saw_age = false;
        for (self.items.items) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "age")) {
                if (!saw_age) {
                    saw_age = true;
                    item_count += 1;
                    total_bytes += header.name.len + age_value.len;
                }
            } else {
                item_count += 1;
                total_bytes += header.name.len + header.value.len;
            }
        }
        if (!saw_age) {
            item_count += 1;
            total_bytes += "age".len + age_value.len;
        }
        try result.items.ensureTotalCapacityPrecise(allocator, item_count);
        try result.storage.ensureTotalCapacityPrecise(allocator, total_bytes);
        var wrote_age = false;
        for (self.items.items) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "age")) {
                if (wrote_age) continue;
                wrote_age = true;
                const name_start = result.storage.items.len;
                result.storage.appendSliceAssumeCapacity(header.name);
                const val_start = result.storage.items.len;
                result.storage.appendSliceAssumeCapacity(age_value);
                result.items.appendAssumeCapacity(.{
                    .name = result.storage.items[name_start .. name_start + header.name.len],
                    .value = result.storage.items[val_start .. val_start + age_value.len],
                });
            } else {
                const name_start = result.storage.items.len;
                result.storage.appendSliceAssumeCapacity(header.name);
                const val_start = result.storage.items.len;
                result.storage.appendSliceAssumeCapacity(header.value);
                result.items.appendAssumeCapacity(.{
                    .name = result.storage.items[name_start .. name_start + header.name.len],
                    .value = result.storage.items[val_start .. val_start + header.value.len],
                });
            }
        }
        if (!wrote_age) {
            const name_start = result.storage.items.len;
            result.storage.appendSliceAssumeCapacity("age");
            const val_start = result.storage.items.len;
            result.storage.appendSliceAssumeCapacity(age_value);
            result.items.appendAssumeCapacity(.{
                .name = result.storage.items[name_start .. name_start + "age".len],
                .value = result.storage.items[val_start .. val_start + age_value.len],
            });
        }
        return result;
    }

    fn size(self: *const HeaderList) usize {
        var total: usize = 0;
        for (self.items.items) |header| total += header.name.len + header.value.len;
        return total;
    }
};

pub const Request = struct {
    url: []const u8,
    /// Caller headers plus the cache's conditionals on a revalidation.
    headers: []const Header,
};

pub const Response = struct {
    status: u16,
    headers: HeaderList,
    body: []u8,

    pub fn deinit(self: *Response, allocator: Allocator) void {
        self.headers.deinit();
        allocator.free(self.body);
        self.* = undefined;
    }
};

/// A remote transport. It runs on a worker thread (or inline for a plain
/// `std.Io`) and must return owned headers and body. `io` is the backing Io the
/// worker may use; the image cache's window Io must not be used there.
pub const Fetch = struct {
    context: *anyopaque,
    fetch: *const fn (context: *anyopaque, allocator: Allocator, io: Io, request: Request) anyerror!Response,
};

pub const Directives = struct {
    no_cache: bool = false,
    no_store: bool = false,
    must_revalidate: bool = false,
    immutable: bool = false,
    public: bool = false,
    max_age_ms: ?i64 = null,
    max_stale_ms: ?i64 = null,
    min_fresh_ms: ?i64 = null,
    stale_while_revalidate_ms: ?i64 = null,
};

pub const StoreDecision = enum {
    yes,
    no_store_request,
    no_store_response,
    no_status,
    no_missing_expiration,
    no_unlikely_reuse,
    no_vary_star,
    no_too_large,
};

pub const ReuseDecision = enum { use, validate, miss };

/// WebKit `isStatusCodeCacheableByDefault`. 206 is omitted from storage by the
/// store decision below because this cache has no range support.
pub fn isStatusCodeCacheableByDefault(status: u16) bool {
    return switch (status) {
        200, 203, 204, 206, 300, 301, 404, 405, 410, 414, 501 => true,
        else => false,
    };
}

/// Parses `Cache-Control` from owned response headers, including the deprecated
/// `Pragma: no-cache` fallback.
pub fn parseResponseDirectives(headers: *const HeaderList) Directives {
    var result = Directives{};
    for (headers.items.items) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "cache-control")) {
            parseDirectiveValue(&result, header.value);
        }
    }
    if (!result.no_cache) {
        if (headers.get("pragma")) |pragma| {
            if (containsIgnoreCase(pragma, "no-cache")) result.no_cache = true;
        }
    }
    return result;
}

/// Parses `Cache-Control` from borrowed request headers.
pub fn parseRequestDirectives(headers: []const Header) Directives {
    var result = Directives{};
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "cache-control")) {
            parseDirectiveValue(&result, header.value);
        }
    }
    if (!result.no_cache) {
        for (headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "pragma") and containsIgnoreCase(header.value, "no-cache")) {
                result.no_cache = true;
            }
        }
    }
    return result;
}

fn parseDirectiveValue(result: *Directives, value: []const u8) void {
    var rest = value;
    while (rest.len > 0) {
        const comma = findComma(rest) orelse rest.len;
        const part = std.mem.trim(u8, rest[0..comma], " \t\r\n");
        rest = if (comma < rest.len) rest[comma + 1 ..] else "";
        if (part.len == 0) continue;
        const equal = std.mem.indexOfScalar(u8, part, '=');
        const raw_name = if (equal) |position| part[0..position] else part;
        const name = std.mem.trim(u8, raw_name, " \t");
        var raw_value = if (equal) |position| std.mem.trim(u8, part[position + 1 ..], " \t") else "";
        if (raw_value.len >= 2 and raw_value[0] == '"' and raw_value[raw_value.len - 1] == '"') {
            raw_value = raw_value[1 .. raw_value.len - 1];
        }
        // A no-cache directive with a field list is only meaningful for proxy
        // caches; browser caches ignore it (RFC 9111 section 5.2.2.2).
        if (std.ascii.eqlIgnoreCase(name, "no-cache")) {
            if (raw_value.len == 0) result.no_cache = true;
        } else if (std.ascii.eqlIgnoreCase(name, "no-store")) {
            result.no_store = true;
        } else if (std.ascii.eqlIgnoreCase(name, "must-revalidate")) {
            result.must_revalidate = true;
        } else if (std.ascii.eqlIgnoreCase(name, "immutable")) {
            result.immutable = true;
        } else if (std.ascii.eqlIgnoreCase(name, "public")) {
            result.public = true;
        } else if (std.ascii.eqlIgnoreCase(name, "max-age")) {
            if (result.max_age_ms == null) result.max_age_ms = parseSeconds(raw_value);
        } else if (std.ascii.eqlIgnoreCase(name, "max-stale")) {
            if (result.max_stale_ms == null) {
                result.max_stale_ms = if (raw_value.len == 0) std.math.maxInt(i64) else parseSeconds(raw_value);
            }
        } else if (std.ascii.eqlIgnoreCase(name, "min-fresh")) {
            if (result.min_fresh_ms == null) result.min_fresh_ms = parseSeconds(raw_value);
        } else if (std.ascii.eqlIgnoreCase(name, "stale-while-revalidate")) {
            if (result.stale_while_revalidate_ms == null) {
                result.stale_while_revalidate_ms = parseSeconds(raw_value);
            }
        }
    }
}

fn parseSeconds(value: []const u8) ?i64 {
    if (value.len == 0) return null;
    const seconds = std.fmt.parseInt(i64, value, 10) catch return null;
    if (seconds < 0) return null;
    return std.math.mul(i64, seconds, 1000) catch std.math.maxInt(i64);
}

fn findComma(value: []const u8) ?usize {
    var in_quotes = false;
    for (value, 0..) |character, index| {
        if (character == '"') in_quotes = !in_quotes;
        if (character == ',' and !in_quotes) return index;
    }
    return null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn computeInitialAgeMs(headers: *const HeaderList, response_ms: i64) i64 {
    const date_ms = headers.get("date") orelse "";
    const apparent_age = if (parseHttpDate(date_ms)) |date| @max(0, response_ms - date) else 0;
    const age_value = if (headers.get("age")) |value| (parseSeconds(value) orelse 0) else 0;
    return @max(apparent_age, age_value);
}

/// WebKit `computeCurrentAge`: apparent age from `Date`, corrected by `Age`, plus
/// the time the response has been resident in the cache.
pub fn currentAgeMs(headers: *const HeaderList, response_ms: i64, now_ms: i64) i64 {
    const corrected_initial_age = computeInitialAgeMs(headers, response_ms);
    const resident_time = @max(0, now_ms - response_ms);
    return corrected_initial_age + resident_time;
}

fn freshnessLifetimeMsFromDirectives(headers: *const HeaderList, directives: Directives, status: u16, response_ms: i64) i64 {
    if (directives.max_age_ms) |max_age| return max_age;

    const date_ms = if (headers.get("date")) |value| parseHttpDate(value) else null;
    const effective_date = date_ms orelse response_ms;
    if (headers.get("expires")) |expires| {
        if (parseHttpDate(expires)) |value| return @max(0, value - effective_date);
        return 0;
    }

    return switch (status) {
        301, 410 => 24 * 60 * 60 * 1000,
        else => if (headers.get("last-modified")) |last_modified| blk: {
            const modified = parseHttpDate(last_modified) orelse break :blk 0;
            break :blk @max(0, @divTrunc((effective_date - modified), 10));
        } else 0,
    };
}

/// WebKit `computeFreshnessLifetimeForHTTPFamily`.
pub fn freshnessLifetimeMs(headers: *const HeaderList, status: u16, response_ms: i64) i64 {
    const directives = parseResponseDirectives(headers);
    return freshnessLifetimeMsFromDirectives(headers, directives, status, response_ms);
}

pub fn hasValidators(headers: *const HeaderList) bool {
    return headers.has("etag") or headers.has("last-modified");
}

/// WebKit `makeStoreDecision`, reduced to the HTTP-family GET resources this
/// cache sees. No 206 (no range support), no redirect-chain cache status and no
/// media-streaming heuristic.
pub fn storeDecision(
    status: u16,
    response_headers: *const HeaderList,
    request_headers: []const Header,
    now_ms: i64,
    body_len: usize,
    max_entry_bytes: usize,
) StoreDecision {
    const request_directives = parseRequestDirectives(request_headers);
    if (request_directives.no_store) return .no_store_request;
    const response_directives = parseResponseDirectives(response_headers);
    if (response_directives.no_store) return .no_store_response;
    if (status == 304 or status == 206) return .no_status;
    if (!isStatusCodeCacheableByDefault(status)) {
        const has_expiration = response_headers.has("expires") or response_directives.max_age_ms != null;
        if (!has_expiration and !response_directives.public) return .no_missing_expiration;
    }
    if (body_len > max_entry_bytes) return .no_too_large;
    if (varyHasStar(response_headers)) return .no_vary_star;

    const lifetime = freshnessLifetimeMsFromDirectives(response_headers, response_directives, status, now_ms);
    const allowed_stale = response_directives.stale_while_revalidate_ms orelse 0;
    const has_fresh_lifetime = !response_directives.no_cache and lifetime > 0;
    if (!hasValidators(response_headers) and !has_fresh_lifetime and allowed_stale <= 0) {
        return .no_unlikely_reuse;
    }
    return .yes;
}

fn reuseDecisionResolved(
    request_directives: Directives,
    response_no_cache: bool,
    response_must_revalidate: bool,
    has_validators: bool,
    age: i64,
    lifetime: i64,
) ReuseDecision {
    if (request_directives.no_store) return .miss;
    if (request_directives.no_cache) {
        return if (has_validators) .validate else .miss;
    }
    if (response_no_cache) {
        return if (has_validators) .validate else .miss;
    }
    if (request_directives.max_age_ms) |max_age| {
        if (max_age == 0) return if (has_validators) .validate else .miss;
    }

    if (age <= lifetime) {
        if (request_directives.max_age_ms) |max_age| {
            if (age > max_age) return if (has_validators) .validate else .miss;
        }
        if (request_directives.min_fresh_ms) |min_fresh| {
            if (age + min_fresh > lifetime) return if (has_validators) .validate else .miss;
        }
        return .use;
    }

    if (!response_must_revalidate) {
        const max_staleness = request_directives.max_stale_ms orelse 0;
        if (request_directives.max_stale_ms != null and age - lifetime <= max_staleness) return .use;
    }

    return if (has_validators) .validate else .miss;
}

/// WebKit `responseNeedsRevalidation` for the request/server directives that
/// apply to a private cache. A stale response within its
/// `stale-while-revalidate` window is validated synchronously instead of
/// serving stale while a background job runs.
pub fn reuseDecision(
    status: u16,
    response_headers: *const HeaderList,
    request_headers: []const Header,
    response_ms: i64,
    now_ms: i64,
) ReuseDecision {
    const request_directives = parseRequestDirectives(request_headers);
    const response_directives = parseResponseDirectives(response_headers);
    const validators = hasValidators(response_headers);
    const age = currentAgeMs(response_headers, response_ms, now_ms);
    const lifetime = freshnessLifetimeMsFromDirectives(response_headers, response_directives, status, response_ms);
    return reuseDecisionResolved(
        request_directives,
        response_directives.no_cache,
        response_directives.must_revalidate,
        validators,
        age,
        lifetime,
    );
}

/// Headers a 304 must not overwrite in the stored response. Ported from WebKit
/// (itself based on Chromium's `HttpResponseHeaders`).
const headers_ignored_after_revalidation = [_][]const u8{
    "allow",
    "connection",
    "content-disposition",
    "content-encoding",
    "content-language",
    "content-length",
    "content-location",
    "content-range",
    "content-type",
    "etag",
    "keep-alive",
    "last-modified",
    "proxy-authenticate",
    "proxy-connection",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "www-authenticate",
    "x-frame-options",
    "x-xss-protection",
};

const header_prefixes_ignored_after_revalidation = [_][]const u8{
    "x-content-",
    "x-webkit-",
};

fn shouldUpdateAfterRevalidation(name: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(name, "content-security-")) return true;
    for (headers_ignored_after_revalidation) |ignored| {
        if (std.ascii.eqlIgnoreCase(name, ignored)) return false;
    }
    for (header_prefixes_ignored_after_revalidation) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return false;
    }
    return true;
}

/// RFC 9111 section 4.3.4: update the stored response's headers from a 304.
pub fn updateHeadersAfterRevalidation(stored: *HeaderList, validating: *const HeaderList) void {
    for (validating.items.items) |header| {
        if (!shouldUpdateAfterRevalidation(header.name)) continue;
        stored.set(header.name, header.value) catch {};
    }
}

fn varyHasStar(headers: *const HeaderList) bool {
    for (headers.items.items) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "vary")) continue;
        var iterator = std.mem.splitScalar(u8, header.value, ',');
        while (iterator.next()) |part| {
            if (std.mem.eql(u8, std.mem.trim(u8, part, " \t"), "*")) return true;
        }
    }
    return false;
}

/// Hashes the Cookie header for a `Vary: Cookie` key so the cache never stores
/// cookie values (WebKit uses a salted digest for the same reason).
fn cookieDigest(self: *const Cache, allocator: Allocator, value: []const u8) ![]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&self.salt);
    hasher.update(value);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

fn requestValue(allocator: Allocator, cache: ?*const Cache, request_headers: []const Header, name: []const u8) ![]u8 {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (request_headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
        if (joined.items.len > 0) try joined.appendSlice(allocator, ", ");
        try joined.appendSlice(allocator, header.value);
    }
    if (std.ascii.eqlIgnoreCase(name, "cookie")) {
        if (cache) |value| return cookieDigest(value, allocator, joined.items);
    }
    return allocator.dupe(u8, joined.items);
}

fn collectVary(
    cache: *const Cache,
    allocator: Allocator,
    response_headers: *const HeaderList,
    request_headers: []const Header,
) !?HeaderList {
    var result = HeaderList.init(allocator);
    errdefer result.deinit();
    var lower_stack: [128]u8 = undefined;
    for (response_headers.items.items) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "vary")) continue;
        var iterator = std.mem.splitScalar(u8, header.value, ',');
        while (iterator.next()) |part| {
            const name = std.mem.trim(u8, part, " \t");
            if (name.len == 0) continue;
            if (std.mem.eql(u8, name, "*")) {
                result.deinit();
                return null;
            }
            var heap_name: ?[]u8 = null;
            defer if (heap_name) |allocated| allocator.free(allocated);
            const lower_name: []const u8 = if (name.len <= lower_stack.len) blk: {
                for (name, 0..) |ch, idx| lower_stack[idx] = std.ascii.toLower(ch);
                break :blk lower_stack[0..name.len];
            } else blk: {
                const allocated = try std.ascii.allocLowerString(allocator, name);
                heap_name = allocated;
                break :blk allocated;
            };
            const value = try requestValue(allocator, cache, request_headers, lower_name);
            defer allocator.free(value);
            try result.append(lower_name, value);
        }
    }
    return result;
}

fn verifyVary(cache: *const Cache, entry_vary: *const HeaderList, request_headers: []const Header) bool {
    for (entry_vary.items.items) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "cookie")) {
            var hasher = std.crypto.hash.sha2.Sha256.init(.{});
            hasher.update(&cache.salt);
            var wrote_any = false;
            for (request_headers) |req| {
                if (!std.ascii.eqlIgnoreCase(req.name, header.name)) continue;
                if (wrote_any) hasher.update(", ");
                hasher.update(req.value);
                if (req.value.len > 0) wrote_any = true;
            }
            var digest: [32]u8 = undefined;
            hasher.final(&digest);
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (!std.mem.eql(u8, &hex, header.value)) return false;
            continue;
        }
        var pos: usize = 0;
        for (request_headers) |req| {
            if (!std.ascii.eqlIgnoreCase(req.name, header.name)) continue;
            if (pos > 0) {
                if (pos + 2 > header.value.len or !std.mem.eql(u8, header.value[pos .. pos + 2], ", ")) return false;
                pos += 2;
            }
            if (pos + req.value.len > header.value.len or !std.mem.eql(u8, header.value[pos .. pos + req.value.len], req.value)) return false;
            pos += req.value.len;
        }
        if (pos != header.value.len) return false;
    }
    return true;
}

const Entry = struct {
    url: []u8,
    status: u16,
    headers: HeaderList,
    body: []u8,
    response_ms: i64,
    vary: HeaderList,
    initial_age_ms: i64 = 0,
    freshness_lifetime_ms: i64 = 0,
    cached_size: usize = 0,
    response_no_cache: bool = false,
    response_must_revalidate: bool = false,
    has_validators: bool = false,
    lru_prev: ?*Entry = null,
    lru_next: ?*Entry = null,

    fn computeSize(self: *const Entry) usize {
        return self.url.len + self.body.len + self.headers.size() + self.vary.size();
    }

    fn refreshMetadata(self: *Entry) void {
        const directives = parseResponseDirectives(&self.headers);
        self.response_no_cache = directives.no_cache;
        self.response_must_revalidate = directives.must_revalidate;
        self.initial_age_ms = computeInitialAgeMs(&self.headers, self.response_ms);
        self.freshness_lifetime_ms = freshnessLifetimeMsFromDirectives(&self.headers, directives, self.status, self.response_ms);
        self.has_validators = hasValidators(&self.headers);
        self.cached_size = self.computeSize();
    }

    fn currentAgeMsAt(self: *const Entry, now_ms: i64) i64 {
        return self.initial_age_ms + @max(@as(i64, 0), now_ms - self.response_ms);
    }
};

const Bucket = struct {
    url: []u8,
    entries: std.ArrayList(*Entry) = .empty,
};

pub const Cache = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    max_bytes: usize,
    max_entries: usize,
    bytes: usize = 0,
    buckets: std.StringHashMapUnmanaged(*Bucket) = .empty,
    /// Intrusive LRU list: `lru_head` is least-recently-used (eviction end),
    /// `lru_tail` is most-recently-used.
    lru_head: ?*Entry = null,
    lru_tail: ?*Entry = null,
    entry_count: usize = 0,
    salt: [32]u8 = @splat(0),
    lock_state: std.atomic.Mutex = .unlocked,

    pub fn init(allocator: Allocator, max_bytes: usize, io: Io) !*Cache {
        const self = try allocator.create(Cache);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .max_bytes = @max(max_bytes, 1),
            .max_entries = default_max_entries,
        };
        std.Io.random(io, &self.salt);
        return self;
    }

    pub fn deinit(self: *Cache) void {
        self.release();
    }

    fn release(self: *Cache) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.clear();
        self.buckets.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn lock(self: *Cache) void {
        while (!self.lock_state.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Cache) void {
        self.lock_state.unlock();
    }

    pub fn clear(self: *Cache) void {
        while (self.lru_tail) |entry| {
            self.removeEntry(entry);
        }
        self.bytes = 0;
    }

    /// Returns a response for `url`, fetching (and conditionally revalidating)
    /// through `impl` when needed. The caller owns the returned response and
    /// frees it with `Response.deinit`.
    pub fn fetch(
        self: *Cache,
        caller: Allocator,
        io: Io,
        impl: Fetch,
        url: []const u8,
        request_headers: []const Header,
        now_ms: i64,
    ) !Response {
        _ = self.refs.fetchAdd(1, .monotonic);
        defer self.release();
        const key = stripFragment(url);
        const request_directives = parseRequestDirectives(request_headers);
        if (request_directives.no_store) {
            return callFetch(impl, caller, io, .{ .url = url, .headers = request_headers });
        }

        var scratch: ?std.heap.ArenaAllocator = null;
        defer if (scratch) |*arena| arena.deinit();

        var conditionals: std.ArrayList(Header) = .empty;
        var decision: ReuseDecision = .miss;
        var cached_response: ?Response = null;
        {
            self.lock();
            defer self.unlock();
            if (self.findEntry(key, request_headers)) |entry| {
                const age = entry.currentAgeMsAt(now_ms);
                decision = reuseDecisionResolved(
                    request_directives,
                    entry.response_no_cache,
                    entry.response_must_revalidate,
                    entry.has_validators,
                    age,
                    entry.freshness_lifetime_ms,
                );
                switch (decision) {
                    .use => cached_response = try self.copyResponse(caller, entry, age),
                    .validate => {
                        scratch = std.heap.ArenaAllocator.init(caller);
                        const scratch_alloc = scratch.?.allocator();
                        try conditionals.appendSlice(scratch_alloc, request_headers);
                        const had_etag = hasHeader(request_headers, "if-none-match");
                        const had_modified = hasHeader(request_headers, "if-modified-since");
                        // Copy the validators before suspending: another
                        // thread (or window fiber) can evict or replace the
                        // entry while the fetch is in flight.
                        if (!had_etag) {
                            if (entry.headers.get("etag")) |etag| {
                                try conditionals.append(scratch_alloc, .{
                                    .name = "If-None-Match",
                                    .value = try scratch_alloc.dupe(u8, etag),
                                });
                            }
                        }
                        if (!had_modified) {
                            if (entry.headers.get("last-modified")) |modified| {
                                try conditionals.append(scratch_alloc, .{
                                    .name = "If-Modified-Since",
                                    .value = try scratch_alloc.dupe(u8, modified),
                                });
                            }
                        }
                    },
                    .miss => {},
                }
            }
        }
        if (cached_response) |response| return response;

        if (decision == .validate) {
            var response = try callFetch(impl, caller, io, .{ .url = url, .headers = conditionals.items });
            if (response.status == 304) {
                var result: ?Response = null;
                {
                    self.lock();
                    defer self.unlock();
                    if (self.findEntry(key, request_headers)) |current| {
                        updateHeadersAfterRevalidation(&current.headers, &response.headers);
                        current.response_ms = now_ms;
                        self.accountEntry(current);
                        result = try self.copyResponse(caller, current, current.currentAgeMsAt(now_ms));
                    }
                }
                response.deinit(caller);
                if (result) |value| return value;
                // The stored response disappeared while the conditional
                // request was in flight. Ask for the full body again.
                var retry = try callFetch(impl, caller, io, .{ .url = url, .headers = request_headers });
                {
                    self.lock();
                    defer self.unlock();
                    self.maybeStore(key, request_headers, &retry, now_ms) catch {};
                }
                return retry;
            }
            {
                self.lock();
                defer self.unlock();
                self.maybeStore(key, request_headers, &response, now_ms) catch {};
            }
            return response;
        }

        var response = try callFetch(impl, caller, io, .{ .url = url, .headers = request_headers });
        {
            self.lock();
            defer self.unlock();
            self.maybeStore(key, request_headers, &response, now_ms) catch {};
        }
        return response;
    }

    pub fn invalidate(self: *Cache, url: []const u8) void {
        self.lock();
        defer self.unlock();
        const key = stripFragment(url);
        // Re-fetch the bucket after each removal: `removeEntry` frees the
        // bucket once its last variant is gone.
        while (self.buckets.get(key)) |bucket| {
            if (bucket.entries.items.len == 0) break;
            self.removeEntry(bucket.entries.items[bucket.entries.items.len - 1]);
        }
    }

    fn findEntry(self: *Cache, key: []const u8, request_headers: []const Header) ?*Entry {
        const bucket = self.buckets.get(key) orelse return null;
        for (bucket.entries.items) |entry| {
            if (entry.vary.items.items.len > 0 and !verifyVary(self, &entry.vary, request_headers)) continue;
            self.touch(entry);
            return entry;
        }
        return null;
    }

    fn maybeStore(self: *Cache, key: []const u8, request_headers: []const Header, response: *const Response, now_ms: i64) !void {
        const decision = storeDecision(response.status, &response.headers, request_headers, now_ms, response.body.len, self.max_bytes);
        if (decision != .yes) return;
        var vary = (try collectVary(self, self.allocator, &response.headers, request_headers)) orelse return;
        var vary_owned = true;
        errdefer if (vary_owned) vary.deinit();

        // Replace an identical variant.
        if (self.buckets.get(key)) |bucket| {
            for (bucket.entries.items) |entry| {
                if (sameVary(&entry.vary, &vary)) {
                    self.removeEntry(entry);
                    break;
                }
            }
        }

        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.url = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(entry.url);
        entry.body = try self.allocator.dupe(u8, response.body);
        errdefer self.allocator.free(entry.body);
        entry.headers = try response.headers.clone(self.allocator);
        errdefer entry.headers.deinit();
        entry.status = response.status;
        entry.response_ms = now_ms;
        entry.vary = vary;
        errdefer entry.vary.deinit();
        vary_owned = false;
        entry.lru_prev = null;
        entry.lru_next = null;
        entry.refreshMetadata();

        var bucket = self.buckets.get(key);
        if (bucket == null) {
            const created = try self.allocator.create(Bucket);
            const created_url = self.allocator.dupe(u8, key) catch |err| {
                self.allocator.destroy(created);
                return err;
            };
            created.* = .{ .url = created_url };
            self.buckets.put(self.allocator, created.url, created) catch |err| {
                self.allocator.free(created_url);
                self.allocator.destroy(created);
                return err;
            };
            bucket = created;
        }
        try bucket.?.entries.append(self.allocator, entry);
        self.lruAppend(entry);
        self.bytes += entry.cached_size;
        self.evict();
    }

    fn copyResponse(self: *Cache, allocator: Allocator, entry: *Entry, age_ms: i64) !Response {
        _ = self;
        const age_seconds = @divTrunc(age_ms, 1000);
        var age_buffer: [32]u8 = undefined;
        const age = try std.fmt.bufPrint(&age_buffer, "{d}", .{age_seconds});
        var headers = try entry.headers.cloneWithAge(allocator, age);
        errdefer headers.deinit();
        const body = try allocator.dupe(u8, entry.body);
        return .{ .status = entry.status, .headers = headers, .body = body };
    }

    fn accountEntry(self: *Cache, entry: *Entry) void {
        const previous = entry.cached_size;
        entry.refreshMetadata();
        self.bytes = (self.bytes -| previous) + entry.cached_size;
        self.evict();
    }

    fn lruAppend(self: *Cache, entry: *Entry) void {
        entry.lru_prev = self.lru_tail;
        entry.lru_next = null;
        if (self.lru_tail) |tail| {
            tail.lru_next = entry;
        } else {
            self.lru_head = entry;
        }
        self.lru_tail = entry;
        self.entry_count += 1;
    }

    fn lruUnlink(self: *Cache, entry: *Entry) void {
        if (entry.lru_prev) |prev| {
            prev.lru_next = entry.lru_next;
        } else {
            self.lru_head = entry.lru_next;
        }
        if (entry.lru_next) |next| {
            next.lru_prev = entry.lru_prev;
        } else {
            self.lru_tail = entry.lru_prev;
        }
        entry.lru_prev = null;
        entry.lru_next = null;
        self.entry_count -= 1;
    }

    fn touch(self: *Cache, entry: *Entry) void {
        if (self.lru_tail == entry) return;
        self.lruUnlink(entry);
        self.lruAppend(entry);
    }

    fn evict(self: *Cache) void {
        while (self.lru_head) |oldest| {
            if (self.bytes <= self.max_bytes and self.entry_count <= self.max_entries) break;
            self.removeEntry(oldest);
        }
    }

    fn removeEntry(self: *Cache, entry: *Entry) void {
        if (self.buckets.get(entry.url)) |bucket| {
            for (bucket.entries.items, 0..) |item, index| {
                if (item == entry) {
                    _ = bucket.entries.orderedRemove(index);
                    break;
                }
            }
            if (bucket.entries.items.len == 0) {
                _ = self.buckets.remove(entry.url);
                bucket.entries.deinit(self.allocator);
                self.allocator.free(bucket.url);
                self.allocator.destroy(bucket);
            }
        }
        self.lruUnlink(entry);
        self.bytes -|= entry.cached_size;
        self.allocator.free(entry.url);
        entry.headers.deinit();
        self.allocator.free(entry.body);
        entry.vary.deinit();
        self.allocator.destroy(entry);
    }
};

fn sameVary(a: *const HeaderList, b: *const HeaderList) bool {
    if (a.items.items.len != b.items.items.len) return false;
    for (a.items.items) |left| {
        var found = false;
        for (b.items.items) |right| {
            if (std.ascii.eqlIgnoreCase(left.name, right.name) and std.mem.eql(u8, left.value, right.value)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

fn hasHeader(headers: []const Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

fn callFetch(impl: Fetch, caller: Allocator, io: Io, request: Request) !Response {
    return WorkerIo.workerCall(io, fetchOnWorker, .{ impl, caller, WorkerIo.backingIo(io), request });
}

fn fetchOnWorker(impl: Fetch, caller: Allocator, io: Io, request: Request) anyerror!Response {
    return impl.fetch(impl.context, caller, io, request);
}

fn stripFragment(url: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, url, '#') orelse return url;
    return url[0..end];
}

// --- HTTP dates -----------------------------------------------------------

const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const weekday_names = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };

/// Parses the three HTTP date formats (IMF-fixdate, RFC 850 and asctime) into
/// milliseconds since the Unix epoch. All HTTP dates are GMT.
pub fn parseHttpDate(value: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    return parseImf(trimmed) orelse parseRfc850(trimmed) orelse parseAsctime(trimmed);
}

fn parseImf(value: []const u8) ?i64 {
    // Sun, 06 Nov 1994 08:49:37 GMT
    const comma = std.mem.indexOfScalar(u8, value, ',') orelse return null;
    var tokens = std.mem.tokenizeAny(u8, value[comma + 1 ..], " \t");
    const day = std.fmt.parseInt(u16, tokens.next() orelse return null, 10) catch return null;
    const month = monthNumber(tokens.next() orelse return null) orelse return null;
    const year = std.fmt.parseInt(i32, tokens.next() orelse return null, 10) catch return null;
    const time = parseTime(tokens.next() orelse return null) orelse return null;
    const zone = tokens.next() orelse "GMT";
    if (!std.ascii.eqlIgnoreCase(zone, "GMT") and !std.ascii.eqlIgnoreCase(zone, "UTC")) return null;
    return toMillis(year, month, day, time);
}

fn parseRfc850(value: []const u8) ?i64 {
    // Sunday, 06-Nov-94 08:49:37 GMT
    const comma = std.mem.indexOfScalar(u8, value, ',') orelse return null;
    var tokens = std.mem.tokenizeAny(u8, value[comma + 1 ..], " \t");
    const date = tokens.next() orelse return null;
    var parts = std.mem.splitScalar(u8, date, '-');
    const day = std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch return null;
    const month = monthNumber(parts.next() orelse return null) orelse return null;
    const short_year = std.fmt.parseInt(i32, parts.next() orelse return null, 10) catch return null;
    const year = if (short_year >= 70) 1900 + short_year else 2000 + short_year;
    const time = parseTime(tokens.next() orelse return null) orelse return null;
    return toMillis(year, month, day, time);
}

fn parseAsctime(value: []const u8) ?i64 {
    // Sun Nov  6 08:49:37 1994
    var tokens = std.mem.tokenizeAny(u8, value, " \t");
    const weekday = tokens.next() orelse return null;
    var known_weekday = false;
    for (weekday_names) |name| {
        if (std.ascii.eqlIgnoreCase(name, weekday)) known_weekday = true;
    }
    if (!known_weekday) return null;
    const month = monthNumber(tokens.next() orelse return null) orelse return null;
    const day = std.fmt.parseInt(u16, tokens.next() orelse return null, 10) catch return null;
    const time = parseTime(tokens.next() orelse return null) orelse return null;
    const year = std.fmt.parseInt(i32, tokens.next() orelse return null, 10) catch return null;
    return toMillis(year, month, day, time);
}

const TimeOfDay = struct { hour: u8, minute: u8, second: u8 };

fn parseTime(value: []const u8) ?TimeOfDay {
    if (value.len < 8 or value[2] != ':' or value[5] != ':') return null;
    const hour = std.fmt.parseInt(u8, value[0..2], 10) catch return null;
    const minute = std.fmt.parseInt(u8, value[3..5], 10) catch return null;
    const second = std.fmt.parseInt(u8, value[6..8], 10) catch return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    return .{ .hour = hour, .minute = minute, .second = second };
}

fn monthNumber(name: []const u8) ?u8 {
    for (month_names, 0..) |month, index| {
        if (std.ascii.eqlIgnoreCase(month, name)) return @intCast(index + 1);
    }
    return null;
}

fn toMillis(year: i32, month: u8, day: u16, time: TimeOfDay) ?i64 {
    if (year < 1970 or month < 1 or month > 12 or day < 1 or day > 31) return null;
    const days = daysFromCivil(year, month, day);
    const seconds = days * 86400 + @as(i64, time.hour) * 3600 + @as(i64, time.minute) * 60 + time.second;
    return seconds * 1000;
}

/// Howard Hinnant's `days_from_civil`.
fn daysFromCivil(year: i32, month: u8, day: u16) i64 {
    const y: i64 = if (month <= 2) year - 1 else year;
    const era: i64 = @divFloor(y, 400);
    const year_of_era: i64 = y - era * 400;
    const adjusted_month: i64 = @as(i64, month) + (if (month > 2) @as(i64, -3) else @as(i64, 9));
    const day_of_year: i64 = @divFloor(153 * adjusted_month + 2, 5) + @as(i64, day) - 1;
    const day_of_era: i64 = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}
