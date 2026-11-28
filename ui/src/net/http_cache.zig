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
//! conditional request headers.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const WindowIo = @import("../runtime/window_io.zig").WindowIo;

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
    items: std.ArrayListUnmanaged(OwnedHeader) = .empty,

    pub fn init(allocator: Allocator) HeaderList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HeaderList) void {
        for (self.items.items) |header| {
            self.allocator.free(header.name);
            self.allocator.free(header.value);
        }
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn append(self: *HeaderList, name: []const u8, value: []const u8) !void {
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        try self.items.append(self.allocator, .{ .name = owned_name, .value = owned_value });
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
                    self.allocator.free(removed.name);
                    self.allocator.free(removed.value);
                }
            } else {
                index += 1;
            }
        }
        if (first) |position| {
            const replacement = try self.allocator.dupe(u8, value);
            self.allocator.free(self.items.items[position].value);
            self.items.items[position].value = replacement;
            return;
        }
        try self.append(name, value);
    }

    pub fn remove(self: *HeaderList, name: []const u8) void {
        var index: usize = 0;
        while (index < self.items.items.len) {
            if (std.ascii.eqlIgnoreCase(self.items.items[index].name, name)) {
                const removed = self.items.orderedRemove(index);
                self.allocator.free(removed.name);
                self.allocator.free(removed.value);
            } else {
                index += 1;
            }
        }
    }

    pub fn clone(self: *const HeaderList, allocator: Allocator) !HeaderList {
        var result = HeaderList.init(allocator);
        errdefer result.deinit();
        for (self.items.items) |header| try result.append(header.name, header.value);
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

/// WebKit `computeCurrentAge`: apparent age from `Date`, corrected by `Age`, plus
/// the time the response has been resident in the cache.
pub fn currentAgeMs(headers: *const HeaderList, response_ms: i64, now_ms: i64) i64 {
    const date_ms = headers.get("date") orelse "";
    const apparent_age = if (parseHttpDate(date_ms)) |date| @max(0, response_ms - date) else 0;
    const age_value = if (headers.get("age")) |value| (parseSeconds(value) orelse 0) else 0;
    const corrected_initial_age = @max(apparent_age, age_value);
    const resident_time = @max(0, now_ms - response_ms);
    return corrected_initial_age + resident_time;
}

/// WebKit `computeFreshnessLifetimeForHTTPFamily`.
pub fn freshnessLifetimeMs(headers: *const HeaderList, status: u16, response_ms: i64) i64 {
    const directives = parseResponseDirectives(headers);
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

    const lifetime = freshnessLifetimeMs(response_headers, status, now_ms);
    const allowed_stale = response_directives.stale_while_revalidate_ms orelse 0;
    const has_fresh_lifetime = !response_directives.no_cache and lifetime > 0;
    if (!hasValidators(response_headers) and !has_fresh_lifetime and allowed_stale <= 0) {
        return .no_unlikely_reuse;
    }
    return .yes;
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
    if (request_directives.no_store) return .miss;
    if (request_directives.no_cache) {
        return if (hasValidators(response_headers)) .validate else .miss;
    }
    const response_directives = parseResponseDirectives(response_headers);
    if (response_directives.no_cache) {
        return if (hasValidators(response_headers)) .validate else .miss;
    }
    if (request_directives.max_age_ms) |max_age| {
        if (max_age == 0) return if (hasValidators(response_headers)) .validate else .miss;
    }

    const age = currentAgeMs(response_headers, response_ms, now_ms);
    const lifetime = freshnessLifetimeMs(response_headers, status, response_ms);

    if (age <= lifetime) {
        if (request_directives.max_age_ms) |max_age| {
            if (age > max_age) return if (hasValidators(response_headers)) .validate else .miss;
        }
        if (request_directives.min_fresh_ms) |min_fresh| {
            if (age + min_fresh > lifetime) return if (hasValidators(response_headers)) .validate else .miss;
        }
        return .use;
    }

    if (!response_directives.must_revalidate) {
        const max_staleness = request_directives.max_stale_ms orelse 0;
        if (request_directives.max_stale_ms != null and age - lifetime <= max_staleness) return .use;
    }

    return if (hasValidators(response_headers)) .validate else .miss;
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

fn varyNames(allocator: Allocator, headers: *const HeaderList) !?std.ArrayListUnmanaged([]u8) {
    var names: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    for (headers.items.items) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "vary")) continue;
        var iterator = std.mem.splitScalar(u8, header.value, ',');
        while (iterator.next()) |part| {
            const name = std.mem.trim(u8, part, " \t");
            if (name.len == 0) continue;
            if (std.mem.eql(u8, name, "*")) {
                for (names.items) |allocated| allocator.free(allocated);
                names.deinit(allocator);
                return null;
            }
            try names.append(allocator, try std.ascii.allocLowerString(allocator, name));
        }
    }
    return names;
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
    var joined: std.ArrayListUnmanaged(u8) = .empty;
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
    var names = (try varyNames(allocator, response_headers)) orelse return null;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var result = HeaderList.init(allocator);
    errdefer result.deinit();
    for (names.items) |name| {
        const value = try requestValue(allocator, cache, request_headers, name);
        defer allocator.free(value);
        try result.append(name, value);
    }
    return result;
}

fn verifyVary(cache: *const Cache, entry_vary: *const HeaderList, request_headers: []const Header, scratch: Allocator) bool {
    for (entry_vary.items.items) |header| {
        const value = requestValue(scratch, cache, request_headers, header.name) catch return false;
        defer scratch.free(value);
        if (!std.mem.eql(u8, value, header.value)) return false;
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

    fn size(self: *const Entry) usize {
        var total = self.url.len + self.body.len + self.headers.size() + self.vary.size();
        for (self.vary.items.items) |header| total += header.name.len + header.value.len;
        return total;
    }
};

const Bucket = struct {
    url: []u8,
    entries: std.ArrayListUnmanaged(*Entry) = .empty,
};

pub const Cache = struct {
    allocator: Allocator,
    max_bytes: usize,
    max_entries: usize,
    bytes: usize = 0,
    buckets: std.StringHashMapUnmanaged(*Bucket) = .empty,
    /// Least-recently-used first.
    order: std.ArrayListUnmanaged(*Entry) = .empty,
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
        self.clear();
        self.buckets.deinit(self.allocator);
        self.order.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn lock(self: *Cache) void {
        while (!self.lock_state.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Cache) void {
        self.lock_state.unlock();
    }

    pub fn clear(self: *Cache) void {
        while (self.order.items.len > 0) {
            self.removeEntry(self.order.items[self.order.items.len - 1]);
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
        const key = stripFragment(url);
        const request_directives = parseRequestDirectives(request_headers);
        if (request_directives.no_store) {
            return callFetch(impl, caller, io, .{ .url = url, .headers = request_headers });
        }

        var scratch = std.heap.ArenaAllocator.init(caller);
        defer scratch.deinit();
        const scratch_alloc = scratch.allocator();

        var conditionals: std.ArrayListUnmanaged(Header) = .empty;
        var decision: ReuseDecision = .miss;
        var cached_response: ?Response = null;
        {
            self.lock();
            defer self.unlock();
            if (self.findEntry(key, request_headers, now_ms, scratch_alloc)) |entry| {
                decision = reuseDecision(entry.status, &entry.headers, request_headers, entry.response_ms, now_ms);
                switch (decision) {
                    .use => cached_response = try self.copyResponse(caller, entry, now_ms),
                    .validate => {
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
                    if (self.findEntry(key, request_headers, now_ms, scratch_alloc)) |current| {
                        updateHeadersAfterRevalidation(&current.headers, &response.headers);
                        current.response_ms = now_ms;
                        self.accountEntry(current);
                        result = try self.copyResponse(caller, current, now_ms);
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

    fn findEntry(self: *Cache, key: []const u8, request_headers: []const Header, now_ms: i64, scratch: Allocator) ?*Entry {
        _ = now_ms;
        const bucket = self.buckets.get(key) orelse return null;
        for (bucket.entries.items) |entry| {
            if (!verifyVary(self, &entry.vary, request_headers, scratch)) continue;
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
        errdefer _ = bucket.?.entries.pop();
        try self.order.append(self.allocator, entry);
        self.bytes += entry.size();
        self.evict();
    }

    fn copyResponse(self: *Cache, allocator: Allocator, entry: *Entry, now_ms: i64) !Response {
        _ = self;
        var headers = try entry.headers.clone(allocator);
        errdefer headers.deinit();
        const age_seconds = @divTrunc(currentAgeMs(&entry.headers, entry.response_ms, now_ms), 1000);
        var age_buffer: [32]u8 = undefined;
        const age = try std.fmt.bufPrint(&age_buffer, "{d}", .{age_seconds});
        headers.set("age", age) catch {};
        const body = try allocator.dupe(u8, entry.body);
        return .{ .status = entry.status, .headers = headers, .body = body };
    }

    fn accountEntry(self: *Cache, entry: *Entry) void {
        const previous = entry.size();
        _ = previous;
        // Header updates after a 304 change the accounting slightly; recompute
        // the total lazily instead of tracking a per-entry previous size.
        var total: usize = 0;
        for (self.order.items) |item| total += item.size();
        self.bytes = total;
        self.evict();
    }

    fn touch(self: *Cache, entry: *Entry) void {
        for (self.order.items, 0..) |item, index| {
            if (item == entry) {
                _ = self.order.orderedRemove(index);
                self.order.append(self.allocator, entry) catch {};
                return;
            }
        }
    }

    fn evict(self: *Cache) void {
        while (self.order.items.len > 0 and (self.bytes > self.max_bytes or self.order.items.len > self.max_entries)) {
            self.removeEntry(self.order.items[0]);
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
        for (self.order.items, 0..) |item, index| {
            if (item == entry) {
                _ = self.order.orderedRemove(index);
                break;
            }
        }
        self.bytes -|= entry.size();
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
    return WindowIo.workerCall(io, fetchOnWorker, .{ impl, caller, WindowIo.backingIo(io), request });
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
